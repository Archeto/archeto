# Story-Level Planning Support: Reference Mounts, Epic Story Context, Command-Verified Acceptance, and Epic Pair Sessions

**Task:** `bd-miu8dy` (#1968) · **Proposals covered:** `bd-6hu632` (#1788), `bd-2jtoqw` (#1789), `bd-mag0uy` (#1790), `bd-3u5jb2` (#1791) · **Status:** Proposed design

Line numbers refer to `main` at `4dc75b581`. Code paths are relative to `apps/archeto/lib/archeto/` unless they start with `apps/`.

---

## 1. Summary and Design Goals

Four proposals (#1788–#1791) describe one workflow for planning-heavy, multi-ticket stories: read sibling or spec repositories without copying excerpts into prompts, bind an epic to a living planning folder in git, verify acceptance items by running commands instead of relying only on an LLM reading a diff, and plan interactively at the epic level.

This document settles one design for all four, under four constraints:

1. **One shared read-only mount.** #1788, #1789 and #1791 use a single mechanism, `ReferenceMounts`, on every placement: host, bubblewrap jail, local podman, machine nodes, and Kubernetes pods on `mesaana` (cluster-only is the default placement).
2. **The kernel confines writes wherever there is a sandbox, and the server does every story push.** The server pushes a story branch with a credential the workspace chose explicitly, and only when it can prove that the branch is unprotected. What an interactive session on the host can still reach is recorded as a residual risk (§7).
3. **Generic.** No field, prompt or check assumes a planning folder layout, a file name, or a test-first ceremony.
4. **Default unchanged.** Workspaces and tickets that set none of the new fields behave exactly as they do today.

---

## 2. Shared Primitive: Read-Only Reference Mounts (#1788, #1789, #1791)

### 2.1 One descriptor, three callers

| Caller | Source | What is mounted | What the prompt says |
|---|---|---|---|
| #1788 `reference_repos` | The ticket's entries plus those inherited from its epics | `{repo, ref}` at a pinned commit | Repo key, ref, SHA and read-only path |
| #1789 `story_context` | The nearest `:epic` ancestor's `{repo, ref, path}` | Only the folder `path`, at a pinned commit | Listed first, with the instruction to read the folder in full before starting |
| #1791 epic `pair_open` | The epic's `reference_repos`, or the workspace's other `repo_paths` repos when unset (§9, question 4) | Code repos beside the story-branch worktree | Listed as read-only code references |

```elixir
%Archeto.Worker.ReferenceMount{
  name: String.t(),          # deterministic slug, unique per run (e.g. "0-specs", "1-client")
  repo: String.t(),          # workspace `repo_paths` key
  ref: String.t(),           # requested ref (e.g. "origin/main", "story/auth-v2")
  sha: String.t(),           # immutable commit SHA, resolved on the primary
  subpath: String.t() | nil, # repo-relative folder (used by `story_context`)
  mount_path: String.t(),    # the path the agent sees and the prompt names
  source: :ticket | :epic | :story_context | :epic_pair,
  read_first?: boolean(),
  report: [map()]            # entries shown differently from the commit (§2.3)
}
```

Cases every caller shares:

- **The child's repo is also `story_context.repo`.** Valid, for example a planning folder on `story/foo` in the repo whose `main` holds the code. The folder is still mounted read-only at its own path beside the ticket's worktree.
- **Duplicate `(repo, ref, subpath)`.** One mount; `read_first?: true` wins.
- **Same repo on the epic and on the child.** The child's entry replaces the epic's (§3.2).
- **Two refs of one repo on the same ticket.** Allowed. They are two mounts, told apart by the index in `name`.

### 2.2 Resolving a ref to a commit

Resolution runs on the primary, before a slot, run row, container or pod exists:

1. **Repo.** The key goes through the lookup dispatch already uses, `resolve_repo_path/2` (`worker/dispatch.ex:4622`, private today; A1 makes it shared). A key without a checkout refuses with `{:reference_repo_unknown, repo}`. It is never dropped silently.
2. **Ref.** A ref is a branch (`main` or `origin/main`), a tag, or a full commit SHA. Branches are fetched with `Worktree.fetch_origin_tips/2` (`worker/worktree.ex:1361`), which uses the server's own git environment; A1 adds the tag and SHA cases beside it. `Nodes.Checkout.Git` cannot do the fetch: it blanks the user's git config, so it has no credential helper for a private `origin`. A failed fetch refuses with `{:reference_fetch_failed, repo, reason}`; dispatch never falls back to a stale local ref.
3. **Commit.** The ref is resolved to a commit SHA. From here on the SHA identifies the mount.
4. **Tree.** The entries under the SHA (and `subpath`) are listed and judged by the rules in §2.3. An empty listing means the folder does not exist: `{:reference_path_missing, repo, path}`.

Everything except a failed fetch is deterministic: a retry gives the same answer. A1 adds those errors to Autopilot's `@deterministic_dispatch_errors` (`board/autopilot.ex:278`), so the coordinator is told on the first failure. A failed fetch keeps the ordinary retry budget.

**The SHA is pinned across rounds and resumes.**

- The first implementer dispatch stores the resolved entries on the run (`worker_runs.reference_refs`) and copies them into `Issue.review_gate_state` (`tasks/issue.ex:1578`).
- Reviewers, fix rounds and `Dispatch.resume/2` reuse those SHAs and never look at the ref again, so the reviewer judges the diff against the reference state the implementer saw.
- A fresh implementer dispatch resolves the ref again and picks up intentional updates.

### 2.3 What is in the mount

**A plain copy of the committed files, without `.git`.** The primary builds each mount from git objects: `git ls-tree -r -z -l` lists the entries (`Inspect.entries/2`, `nodes/checkout/inspect.ex:32`, already does this) and `git cat-file --batch` streams the blobs, so a regular file has exactly its committed bytes. `Git.run/2` (`nodes/checkout/git.ex:32`) trims its output and merges stderr into it, so A1 adds a streaming sibling with the same safety flags.

Why not the more obvious commands:

- **`git archive`** leaves out every path marked `export-ignore` and rewrites files marked `export-subst`, without an error. A planning folder could be mounted with files missing.
- **`git read-tree` plus `git checkout-index`** restores the missing files, but it is a checkout and applies attributes. In a scratch repo (git 2.47) it wrote CRLF line endings for an `eol=crlf` file and expanded `$Id$` for an `ident` file, and git documents that smudge filters run on checkout.
- **A worktree or clone** brings `.git` along: hooks, config and alternates to guard, and nothing a cluster pod could share.

**One rule per kind of entry, applied once, on the primary, at resolve time.** Every placement gets the result, so no placement can reject a tree that another one accepts:

| In the commit | In the mount | Reported |
|---|---|---|
| Regular file | The exact bytes, mode `0444` (the executable bit is dropped) | No |
| Symlink, wherever it points | A small regular file that contains the link's target text. This is what git itself writes with `core.symlinks=false` | Yes, and flagged when the target is outside the mount |
| Submodule | An empty directory | Yes, with the commit it pins |
| Git LFS pointer | The pointer file as committed; the LFS content is not fetched | Yes |
| Unsafe path (`..`, `.git`, an empty or absolute component, two entries for one path) | Dispatch refuses: `{:reference_unsafe_path, repo, path}` | – |
| Too large: over 256 MiB in one mount, or over 512 MiB or 16 mounts in one run | Dispatch refuses: `{:reference_too_large, repo, bytes}`. Sizes come from `ls-tree -l`, before any blob is read | – |

The report is stored with `reference_refs` and printed under the mount in the prompt ("3 symlinks are shown as text files that name their target: …"), so a reader always knows where the mount differs from the commit.

**Why links become text instead of refusing the run.** A repo with one harmless internal link has to work everywhere or nowhere. A link that is safe on the host can resolve to a different file inside a container, and the pod seed step accepts only regular files and directories. With links turned into text, no symlink reaches any placement. The seed check stays as a tamper check, which an honest tree cannot trigger.

**The same tree everywhere.** The primary builds the tree once, with directories at `0555`. The host and podman mount that directory. For a node or a pod the primary streams the same directory as a tar.gz.

*Trade-off:* there is no `git log` or `git blame` inside a mount. If a workflow needs reference history, an opt-in shallow clone can be added without changing the data model.

### 2.4 Mount paths

```
<Paths.worktree_root()>/_refs/<scope>/<idx>-<sanitized_repo>[/<subpath>]
```

`<scope>` is `pair-<session_id>` for an epic pair session and otherwise the worker's registry key: the ticket id for an implementer, `<ticket>#review…` for a reviewer or fix round. Characters that are not safe in a path become `_`, as in `RunTmp.create/1` (`worker/run_tmp.ex:25`), but the name is not cut short, because it has to stay unique. It is not the run id: a resume creates a new run row (`resumed_from_run_id`) but continues the old transcript, and the paths in that transcript have to stay valid.

Why this location:

1. **Same path everywhere.** The primary and the container use the same absolute path, as `worktree`, `home` and `config_dir` already do.
2. **Clear of `PodSpec`'s reserved paths.** `@reserved` (`node_agent/k8s/pod_spec.ex:121`, checked by the private `reserved?/1` at `:394`) covers `/arb`, `/run/arb`, `/etc`, `/proc` and similar roots. `_refs/` is under none of them, and it is outside the worktree, its `.git` and the config home.
3. **Safe from the worktree sweeper.** `Worktree.orphaned_leaves/2` (`worker/worktree.ex:2025`) never names a directory without a `.git` file.

### 2.5 Placements: delivery, write protection, cleanup

| Placement | How the tree gets there | What stops writes | Cleanup |
|---|---|---|---|
| Host, in the jail (`Sandbox.wrap/3`, `worker/sandbox.ex:127`): agy, qwen and grok in every mode, and Codex reviewers | Built in place | `:readonly_paths`, which `Jail.wrap/2` (`worker/jail.ex:286`) binds with `--ro-bind` after every writable bind, so `sandbox.writable_paths` cannot re-open them. A missing mount makes the jail refuse to start. For agy, qwen and grok, `hide_reads` also masks other runs' `_refs` | When the run ends |
| Host, Codex workers in `:auto` | Built in place | Codex's own kernel sandbox, which lets them write only in the worktree and the git common dir (`agents/codex.ex:157`) | When the run ends |
| Host, no sandbox: Claude (`worker/jail.ex:121`), Codex workers in `:bypass`, and the jailed adapters above where the jail is switched off or cannot run (only `:strict` refuses to start then) | Built in place | File modes `0444`/`0555`, and for Claude the deny rule `Edit(//<mount>/**)`. A process of the same user can `chmod`: accepted residual, §7 | When the run ends |
| Local podman | Built on the host, same path inside | `:readonly_paths` (`worker/container_spawn.ex:438`) become `:ro` binds (`worker/container.ex:229`) | When the run ends |
| Machine node | The node agent downloads the tar.gz to `<run_dir>/refs/<name>` | `:ro` bind | With `<run_dir>` |
| Cluster pod | The `seed` init container downloads the tar.gz into the `work` volume | A `subPath` mount with `readOnly: true` | With the pod's `emptyDir` |

"When the run ends" means deleted with `RunTmp.force_rm_rf/1` (`worker/run_tmp.ex:67`), which makes a read-only tree writable first, in the same places that remove a review checkout or a worktree. The primary also keeps its copy that long for a node or a pod, which may have to download it again. A start with the same scope first removes a leftover tree, and an age-gated `ReferenceMounts.sweep/2` in the worktree sweeper collects what a crash left behind.

**Node and pod plumbing (A2).** Pods cannot reach the primary's disk, so the tree travels over the existing channel:

1. **Spec.** `"reference"` joins `@mount_kinds` in `RunSpec` (`node_agent/run_spec.ex:88`) and in `PodSpec`, with `name`, `path`, `sha` and `subpath`. Name, SHA and subpath are pattern-checked, and the path gets the checks every other mount path gets. The path is the container-side one; the node chooses its own storage.
2. **Manifest.** The boot bundle's `manifest.json` lists names, paths and SHAs, none of them secret. The trees stay out of the bundle, which unpacks into the 64 MiB memory-backed `run` volume (`node_agent/k8s/pod_spec.ex:89`).
3. **Download.** The primary serves `GET /nodes/runs/:run/references/:name` to the node that holds the run, and only for the references pinned for it. In a cluster `PodPlug` relays it as `GET /reference/:name` under the pod's existing `control` client certificate.
4. **Seed.** `seed` fetches each archive with `fetch_controller` (`apps/archeto/priv/k8s_pod/seed:210`), which already retries a broken transfer and rejects a truncated one. It unpacks with `--no-same-owner` into `/arb/work/refs/<name>` and dies on anything but regular files and directories, as it does for the boot bundle (`seed:92`).
5. **Mount.** `PodSpec.work_mounts/2` (`node_agent/k8s/pod_spec.ex:963`) adds the mount for the worker container only. The snapshotter never mounts `refs/`, so references are never part of a checkpoint and never travel back to the primary.

### 2.6 Agent adapters

**A reference is read as text and never loaded as configuration.** A reference repo can contain `.claude/`, `.agents/`, `CLAUDE.md` or `AGENTS.md`. None of it may become settings, skills, plugins or instructions of the run that reads it.

Claude, agy and Codex each have an `--add-dir` flag. None of them gets it:

| Adapter | How the agent reaches the mount | Writes | Why not `--add-dir` |
|---|---|---|---|
| **Claude** (`agents/claude/security.ex:85`) | The path in the prompt, and `permissions.additionalDirectories` in the settings Archeto already generates for workers and pair sessions | Deny rule `Edit(//<mount_path>/**)`, which covers all of its file-editing tools | The flag also loads skills, commands, subagents and plugin settings from the directory's `.claude/`. The settings key gives file access only ([Claude Code docs](https://code.claude.com/docs/en/permissions#additional-directories-grant-file-access-not-configuration)) |
| **agy** (`agents/gemini.ex`) | The path in the prompt. In `:strict` also an allow rule `read_file(<mount_path>)`, written as a literal path because agy's path rules do not match globs (`agents/gemini/security.ex:278`) | No `write_file` rule for the mount | The flag makes the mount part of the workspace ("Add a directory to the workspace"). It is not needed: outside `:strict`, agy reads files outside its workspace anyway (`agents/gemini/security.ex:81`) |
| **Codex** (`agents/codex.ex`) | The path in the prompt | `sandbox_workspace_write.writable_roots` still names only the git common dir (`agents/codex.ex:884`) | The flag makes the directory writable: "Additional directories that should be writable alongside the primary workspace" |
| **Qwen, Grok** | The path in the prompt | Nothing to add; the placement protects the mount (§2.5) | – |

The flag descriptions are quoted from `--help` of the pinned CLIs: agy 1.5.9 and codex-cli 0.179.0. Claude Code is 2.1.354.

---

## 3. Data Model, Inheritance, Migrations and Surface

### 3.1 Schema

Every new column is nullable or has an inert default.

**`Archeto.Tasks.Issue`**

| Field | Type | Meaning and validation |
|---|---|---|
| `reference_repos` | `{:array, :map}`, default `[]` | List of `{"repo", "ref"}`. `repo` must be a `repo_paths` key of the ticket's workspace. `ref` must be a valid git ref: no leading `-`, no `..`, no whitespace or control characters |
| `story_context` | `:map`, null | Epics only. `{"repo", "ref", "path"}`. `ref` is a branch other than the repo's default branch. `path` is relative and normalized, without `..` or NUL. It may not be the repo root or lie under `.git`, `.github` or `.gitlab`, because an epic pair session pushes to it without review (§6.4). The server adds `bound_at` when the field goes from unset to set, and keeps it when repo, ref or path change |
| `story_context_due` | `:string`, null | Written by the server only: the reminder sentence of §5 |
| `acceptance_checks` | `{:array, :map}`, null | The ticket's own checks (item schema below). Workers cannot write them. The markdown `acceptance` field itself does not change |
| `acceptance_checks_path` | `:string`, null | Repo-relative path of a JSON file in the worktree that holds the same items, as an array or as `{"checks": […]}`. The name avoids `--acceptance-file`, which `ArchetoCli.AcceptanceFlags` (`apps/archeto_cli/lib/archeto_cli/acceptance_flags.ex:15`) already uses for markdown |
| `acceptance_append_only` | `:boolean`, default `false` | Turns on the append-only rule of §4.2 for the file at `acceptance_checks_path` |

One check item:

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
  "human": false
}
```

`verify` and `human` are optional. An item has a command, or `human: true`, or neither (then it is prose for the reviewer). Both together are rejected. `expect.exit` defaults to 0; `expect.contains`, when set, must appear in the output.

Two rules keep a check from being ignored silently:

- A ticket with non-empty `acceptance_checks` or an `acceptance_checks_path` satisfies the promotion gate (`tasks/issue/changes/require_acceptance_criteria.ex:37`) even when the markdown `acceptance` is blank. `has_acceptance_criteria?/1` (`worker/review_gate.ex:7725`), which reads only the markdown today, counts them too.
- Commands run in the ReviewGate and nowhere else. Setting a `verify` item or an `acceptance_checks_path` in a workspace that does not require review (`Workspace.review_required?/1`, `tasks/workspace.ex:660`) is refused with a typed error. If review is turned off afterwards, the ticket completes without its checks and its notes say which ones did not run. `human: true` items on the ticket work without a gate (§4.4).

**`Archeto.Workers.Run`** gets `reference_refs` (`{:array, :map}`, null): `repo`, `ref`, `sha`, `subpath`, `source` and `report` for each mount.

**`Archeto.ReviewGate.Round`** gets `check_results` (`:map`, null). Rounds do not record a head today, so the column carries it:

```json
{
  "head_sha": "…", "merge_base": "…",
  "items": [
    {"id": "chk-1", "source": "ticket", "kind": "verify", "text": "…",
     "status": "pass", "exit_code": 0, "duration_ms": 8120, "attempts": 1,
     "inputs": "unchanged", "output_excerpt": "…"}
  ]
}
```

`source` is `ticket` or `repo`, and `(source, id)` identifies an item. `kind` is `verify`, `human` or `append_only`. The statuses are defined in §4.2. `output_excerpt` is at most 2 KiB and goes through `Archeto.Redaction` first.

**`story_context_updates`** is a new table, described in §5.2.

### 3.2 Epic inheritance

Inheritance is computed at read, dispatch and review time by walking `:parent_of` edges upwards. Nothing is copied to children, so changing an epic takes effect for every open child. `parents_of/1` (`tasks/issue.ex:2541`) is private and goes one level; A1 adds a public walk, nearest ancestors first, that visits each ticket once.

- **`story_context`:** the nearest epic that has one. Two epics at the same distance with different values refuse dispatch: `{:ambiguous_story_context, epic_ids}`.
- **`reference_repos`:** merged by `repo` key, nearest first; the ticket's own entries win. Two epics at the same distance that name one repo with different refs refuse dispatch: `{:ambiguous_reference, repo, epic_ids}`.
- **`ticket_show`** returns `effective_reference_repos` and `effective_story_context`, which is what dispatch would mount.

### 3.3 Workspace config (`Archeto.Tasks.Workspace.ConfigSchema`)

| Key | Default | Meaning |
|---|---|---|
| `review.acceptance_verify_timeout_s` | `120` | Time limit for a command that sets no `timeout_s`. Neither may exceed 600 |
| `review.acceptance_verify_budget_s` | `900` | Time limit for all commands of one round |
| `review.acceptance_append_only` | `false` | Turns the append-only rule on for the whole workspace |
| `review.trust_branch_verify_commands` | `false` | Whether commands that are new or changed on the branch are executed (§4.2) |
| `review.short_circuit_failed_verify` | `true` | Whether a failed check skips the LLM reviewer for that round (§4.2) |

### 3.4 Migrations

In `apps/archeto/priv/repo/migrations_common/`, portable Ecto DSL only. Each column belongs to exactly one ticket:

| Migration | Ticket | Adds |
|---|---|---|
| 1 | A1 | `issues.reference_repos`, `worker_runs.reference_refs` |
| 2 | A3 | `issues.story_context`, `issues.story_context_due`, table `story_context_updates` |
| 3 | B1 | `issues.acceptance_checks`, `issues.acceptance_checks_path`, `issues.acceptance_append_only`, `review_gate_rounds.check_results` |

A2, A4, B0 and B2 need no migration. `gate_resolutions.gate` is a text column, so B2's new gate value does not either.

### 3.5 MCP, CLI and REST

| What | MCP | CLI | REST | Ticket |
|---|---|---|---|---|
| Set references | `ticket_create` / `ticket_update` `reference_repos` | `arb ticket create\|update --ref-repo <repo>@<ref>` (repeatable) | same fields on `/api/issues` | A1 |
| See them | `ticket_show`, `worker_show`, `worker_runs` | `arb ticket show`, `arb worker show` | issue and worker serializers | A1 |
| Bind a story folder | `story_context` on `ticket_create` / `ticket_update` | `--story-context <repo>:<ref>:<path>` | same field | A3 |
| Mark a story update handled | `story_context_updated` | `arb ticket story-updated <epic>` | `POST /api/issues/:id/story_updated` | A3 |
| Pair on an epic | `pair_open`, `pair_done` with an epic id | `arb pair <epic>` | `POST /api/issues/:id/pair` | A4 |
| Set checks | `acceptance_checks`, `acceptance_checks_path`, `acceptance_append_only` | `--acceptance-checks <path>`, `--[no-]acceptance-append-only` | same fields | B1 |
| See check results | `review_gate_rounds_list` | `arb review rounds` | rounds serializer | B1 |
| Answer a human item | `review_gate_resolve` with `gate: "human_acceptance"` | `arb review resolve <id> --gate human_acceptance …` | `POST /api/issues/:id/resolve` | B2 |

Workers can set none of these fields. A `:refine` or `:epic_pair` session may set `reference_repos` and `acceptance_*` on the children in its subtree. Neither may change `story_context`, and an `:epic_pair` session may not change `reference_repos` on its own epic either.

---

## 4. ReviewGate: Checks, Human Items and the Verdict Guard (#1790)

### 4.1 Reviewers see the same references

`ReviewGate` reads `reference_refs` from the authoring run. When there is none (`complete_without_author/2` without a run that has them), it resolves once and stores the result on `review_gate_state` and on the reviewer's run. Every reviewer and fix round then gets the same SHAs through the same `ReferenceMounts` code. `review_prompt/1` (`worker/review_gate.ex:10250`) and `PromptBuilder`'s review prompt (`worker/prompt_builder.ex:1217`) print the paths, the SHAs, the report, and the read-first notice for a story folder.

### 4.2 Running the checks

`Archeto.Worker.AcceptanceChecks` runs before every reviewer round: once the round's review checkout exists (`provision_review_checkout/1`, `worker/review_gate.ex:3472`) and before the reviewer starts (`launch_first_reviewer_in_checkout/1`, `:1749`, and `dispatch_next_review/2`, `:5826`). That includes a scoped conflict review. The work happens in a supervised task, so the gate process keeps answering messages.

Items come from `Issue.acceptance_checks` and from the file at `acceptance_checks_path`, as committed at the head under review. A file that is missing or does not parse is a `fail` that says so. Status fields inside the file are ignored: only a live run decides.

**Which commands are executed.** "The merge-base" is `git merge-base origin/<target> <head_sha>`.

| Item | `trust_branch_verify_commands: false` (default) | `true` |
|---|---|---|
| On the ticket | Executed | Executed |
| In the repo file, `verify` identical at the merge-base | Executed | Executed |
| In the repo file, `verify` new or changed on this branch | **Not executed.** Recorded as `not_run`; the reviewer judges the item as prose | Executed, in the same sandbox |

**Append-only.** With the rule on, the file at the head is compared with the file at the merge-base. Items are matched by `id`. Deleting the file, removing or duplicating an `id`, or changing `text`, `verify` or `human` is an `append_only` failure that names the ids. Adding and reordering items is fine. The comparison never uses the tip of `origin/<target>`: an item that another ticket added there after this branch was cut would look like a deletion the worker did not make. With the rule off, changed and removed items do not block, but the reviewer's prompt lists them.

**A passing command is evidence, not proof.** A worker can leave the command alone and edit the test file it runs. So every result records `inputs`, the state of the files and directories named on the command line compared with the merge-base (a trailing `:42` on a test file is ignored):

| `inputs` | Meaning | What a pass is worth |
|---|---|---|
| `unchanged` | No named file differs from the merge-base | The reviewer may take the item as met |
| `changed` (with the paths) | A named file is new or edited on this branch | Evidence only. The prompt names the files; the reviewer must read their diff and decide whether the test still tests the item |
| `untraceable` | The command names no file, e.g. `make check` | Evidence only. The reviewer judges the item |

The reviewer does not have to run the command again in any of these cases. What remains is that the branch's own code decides its exit status (a changed helper or build file can fake a pass), which is why a reviewer is always required.

**Outcomes.** "The command ran and failed" and "the command could not be run" are different things:

| Status | When | What happens |
|---|---|---|
| `pass` | The command ran and matched `expect` | – |
| `fail` | It ran and did not match, or a script inside the checkout is missing or not executable; also every append-only and checks-file failure | Revise pass |
| `timeout` | It ran out of its own time limit. It is run once more in the same round | A second timeout counts as `fail` |
| `unavailable` | The instrument could not run: the sandbox, container or pod did not start, a tool is missing from it (exit 126 or 127), its dependencies are missing (the signatures `PrepushCheck` already knows, `worker/prepush_check.ex:388`), or the round's time budget was used up | Never a revise pass, see below |
| `not_run` | A branch command that is not trusted | The reviewer judges the item |
| `human_pending` | `human: true` | §4.4 |

- **Something failed.** The round is recorded as `request_changes` and goes to the implementer with the command, `cwd`, exit code and output tail. With `short_circuit_failed_verify: true` no reviewer is started. With `false` the reviewer runs too, and its APPROVE is still refused. Items that were `unavailable` in the same round are listed as not evaluated.
- **Nothing failed, but something was `unavailable`.** The gate retries those items twice, after 30 seconds and after 2 minutes; an exhausted budget is not retried. Then it parks the ticket for the coordinator with a new `ReviewPark` reason, `:instrument_unavailable` (`tasks/review_park.ex:82`), which names the cause. No implementer is started, no reviewer is started, and no round is used. Waiting for a free node is not `unavailable`: the checks then wait as a reviewer's placement does today (`hold_for_placement/3`, `worker/review_gate.ex:1949`).
- **Everything passed or needs a person or a reader.** The reviewer starts. Its prompt has a table of the items with status, `inputs` and output, and says that these commands already ran at `<head_sha>`.

**Red to green.** The history comes from the `check_results` of earlier rounds: "failed in round 1, passes in round 2". An item that passes the first time it is evaluated is shown as "pass (never observed failing)". Authors cannot supply a red baseline.

The coordinator's existing override also covers failed checks: `accept_as_is` or `amend` on the review gate lets the head merge. It does not release a human item.

### 4.3 The sandbox for check commands (new work, ticket B0)

Nothing in the code base runs a command offline and without credentials today:

- **Host.** `TestRun.host_exec/2` (`worker/test_run.ex:132`) is a plain `sh -c`. The jail has no offline mode: `network_spec/1` (`worker/jail.ex:373`) takes `nil`, which shares the host's network, or a proxy spec, which is the only way to `--unshare-net`.
- **Podman.** `run_side_command/3` (`worker/container_spawn.ex:2374`) keeps the agent run's proxy bridge and proxy variables. `run_command/3` (`:2342`) is offline, but it reuses the agent's container request (`opts/3`, `:2399`): its name, HOME, CLI mounts, git secrets and credential variables.
- **Cluster.** There is no `exec`, by design (`node_agent/backend/k8s.ex:53`), and the pre-push gate therefore fails open there. A check must not.

B0 adds one runner, `Archeto.Worker.OfflineCommand`. It takes a checkout, a command, a working directory and a time limit. It returns exit status, output and duration, or `{:unavailable, reason}`.

| Backend | What it is |
|---|---|
| **Host jail** | `Jail.wrap/2` gets `network: :offline`: `--unshare-net` with loopback only, no proxy and no `socat`. The runner sets `hide_reads` and `scoped_git`. It binds the checkout read-only, because the reviewer reads the same checkout next; only `_build`, `deps` (`worker/jail.ex:962`) and the repo's `seed_paths` are writable. The command gets a temp directory of its own instead of the shared one (`run_tmp_paths/0`, `:357`), and no git directory is writable |
| **Podman** | A container of its own with `--network=none`, the repo's image and the checkout. Nothing is taken from the agent's run: no git secrets, credential variables, CLI mounts, session HOME or container name |
| **Machine node, cluster pod** | A command-only run: `network: "none"`, empty `secrets`, a read-only checkout of the head, the repo's image, `["sh", "-c", …]`. New here are a dispatcher that is not an agent session, reading the result from the run's exit status and output, a run record, and capacity accounting |

Rules for all three:

- **There is no unsandboxed fallback, and no setting that allows one.** Where bubblewrap does not work (`Jail.available?/0`, `worker/jail.ex:1408`), which includes macOS, the host backend always answers `{:unavailable, :no_sandbox}`, whatever the workspace's security policy says.
- The runner follows the placement of the round's reviewer, so `cluster_only` uses a pod.
- The environment has no forge token, MCP configuration or LLM credential in it.
- `cwd` is resolved inside the checkout, and a path that leaves it is refused.
- A repo that declares test services needs them in the same network namespace. Podman and cluster pods can provide that. The host jail answers `{:unavailable, :needs_test_services}`.
- `run_tests` and the pre-push gate keep the paths they use today.

Known limits:

- **A cluster pod can reach the controller's ports** (operator-accepted, 2026-12-23). The command can open TCP to 9443/9444, because the NetworkPolicy is per pod and `seed` needs them. It has no client certificate and no DNS. Removing the route is tracked in `bd-qoqi3l`.

### 4.4 `human: true` items (ticket B2)

Some items need a person. The reviewer does not judge them, and the merge waits for the operator.

**In the review.** The item is recorded as `human_pending`. The reviewer marks it `[HUMAN]`, and `ReviewVerification` learns that marker (`@criteria_line`, `worker/review_verification.ex:18`), so the item counts as accounted for and is read neither as `[NOT MET]` nor as partial verification.

**The hold.** While a ticket has human items and no acceptance that covers the head, the merge is refused with a new tag, `{:human_acceptance_pending, detail}`. The question is asked with `MergeAuthorization.check/2` (`review_gate/merge_authorization.ex:89`), after its review rule. The items come from the latest reviewer round's `check_results`, or from `Issue.acceptance_checks` when no gate ran. `check/2` lets a merge through when its own read fails; for this question a failed read holds the merge until the next poll.

The design does not touch `auto_merge`, so there is nothing to restore: when the hold ends, the lane carries on with the setting it had. Every path that merges has to treat the tag as waiting, with no merge call, no failure count, no wait limit, and no place held in the merge train:

| Merge path | What it would do with an unknown tag | With B2 |
|---|---|---|
| Watchdog: `apply_guarded_merge/2` (`worker/watchdog.ex:2794`), through `do_safe_merge/2` (`:8537`) | Count a failed merge and page the coordinator | Keep polling without a limit, as `handle_nonauthor_approval/2` (`:3167`) does for a missing reviewer |
| Watchdog merge retry: `detached_attempt_merge/2` (`:2383`) | Give up after a few failures | Wait without counting |
| MergeQueue: `merge_guarded/2` (`workflows/merge_queue.ex:1676`) and `try_merge/2` (`:2460`) | Crash the queue: `check_authorization/3` (`:1698`) has no clause for it. Behind that, the catch-all (`:2526`) would mark the item `:failed`, with no way back | Leave the item's status alone and ask again next tick |
| `direct` repos: `Worker.do_open_mr/5` (`worker.ex:11449`) | Never asked. `Direct.open/4` (`mergers/direct.ex:109`) **is** the merge | Ask before `open/4`. The ticket stays Active and keeps its worker slot while it waits |

**Asking.** When the merge is otherwise ready (approved and CI green), the lane raises a stored cause, `:awaiting_human_acceptance`, owned by the operator, whose detail lists the items. It uses `raise_cause/4` with `keep_existing: true` and raises it again on a later poll if something cleared it. A manual lane (`auto_merge: false`, `worker/watchdog.ex:2710`) asks this first and raises `:awaiting_manual_merge` only after the acceptance.

**Answering.** `:human_acceptance` becomes a fourth gate on the existing resolution path (`@gates`, `review_gate/resolution.ex:79`):

| Decision | Who | Effect |
|---|---|---|
| `accept_as_is` | Operator only | The hold ends. A hosted lane merges on its next poll. A `direct` ticket re-enters through `Worker.resume_merge_after_ruling/2` (`worker.ex:1231`), or `complete_without_author/2` (`:1272`) when no gate ran |
| `send_back` | Coordinator or operator | `SendBackDispatch` (`review_gate/send_back_dispatch.ex:52`) starts an implementer, as for any gate. The next round records the items as pending again |
| `reject` | Operator only | The merge stays refused. While this is the newest answer, the attention is `:merge_blocked`, owned by the coordinator, with the operator's reason. The coordinator sends the ticket back or closes it |
| `amend` | – | Refused; it has no meaning for this gate |

"Operator only" is decided by `Guardrails.Authority.from_scope/1` (`guardrails/authority.ex:38`), so a coordinator token cannot accept or reject. The answer can be given on the ticket page, with `review_gate_resolve`, with `POST /api/issues/:id/resolve`, or on the CLI:

```
arb review resolve <id> --gate human_acceptance --accept-as-is "<why>"    # or --send-back, --reject
```

The send-back brief (`worker/send_back_brief.ex`) needs one change: for this gate it names the human items, and it leaves out the last reviewer findings, which it would otherwise append although they are resolved.

**How long an acceptance lasts.** It covers the head it was recorded against. When that head is only synced with the target, the acceptance moves to the new head. `BaselineCarry` (`review_gate/baseline_carry.ex`) does this today for rulings and approvals, on a proof it computes itself (`Mergers.SyncProof.verify/4`, `mergers/sync_proof.ex:52`); B2 adds the acceptance as a third kind. Any other new commit asks again. The newest answer counts. Everything is read from rows, so the hold survives a server or Watchdog restart.

**Two limits.**

- `ticket_verify` is not part of this. It accepts only a ticket in `:verifying` (`ensure_awaiting/1`, `tasks/verification.ex:228-229`), which is after the merge.
- A person can still merge the PR at the forge. Archeto cannot prevent that; it finalizes the ticket as usual and writes the unanswered items into the ticket's notes.

Until B2 lands, B1 refuses `human: true` on a ticket with a typed error and records such items in a repo file as `not_run`. Otherwise they would be accepted and then ignored.

### 4.5 The verdict guard (`bd-wnmi62`, #1601)

#1601 lets a reviewer close its own verification-only finding with `[VERIFIED]` and `VERIFICATION: FULL`. Checks fit beside it and never lead to `verdict_guard_exhausted`:

1. **A failed check is not a finding.** It lives in `check_results`. The round's `findings` text holds a readable summary without finding ids, so `ReviewFindings.approval_gap/3` never asks for a disposition. The next round runs the command again, and that result settles it.
2. **A failed check blocks APPROVE.** This is the first clause of `dispatch_verdict/2` (`worker/review_gate.ex:4603`), ahead of the conflict-round clause, which skips the criteria guards. It holds even when the reviewer wrote `[MET]`.
3. **No false PARTIAL.** A reviewer that says it did not repeat commands that already ran is treated like one that relies on green CI (`partial_only_full_suite?/1`, `worker/review_verification.ex:55`).

---

## 5. "Story Context Update Due" (#1789)

When a child of an epic with a `story_context` lands, somebody should check whether the planning folder is still true. The coordinator gets **one** attention item per epic, which lists every child that landed since the last time it was handled.

### 5.1 Why it is derived and not raised

A ticket has one *stored* attention cause. Others are *derived* each time the ticket is read. The stored cause does not work for this:

- `Attention.raise_cause/4` (`tasks/attention.ex:73`) writes only to Active, Merging and Verifying tickets (`@open_states`, `:62`). For a Backlog or Queued epic it stores nothing and reports success.
- There is one slot, so another cause would replace the reminder.
- Every transition of the epic clears the slot and resolves the ticket's open escalations (`tasks/issue/changes/transition.ex:62`).
- A repeated escalation replaces the subject and body of the open one (`messages/escalation.ex:85`), so earlier children would be lost.

So the landed children are stored in a table of their own, and the attention item is derived from it. No escalation is posted, and no `EscalationKind` is added.

### 5.2 What is stored

Table `story_context_updates`, one row per landing:

| Column | Meaning |
|---|---|
| `epic_id`, `child_id` | The epic that owns the story context, and the child that landed |
| `child_title`, `pr_ref` | Copied at landing |
| `landed_at` | The `at` of the child's row in the transition log (`tasks/ticket_transition.ex`) |
| `handled_at`, `handled_by`, `note` | Null while the row is open |

`(epic_id, child_id, landed_at)` is unique.

`issues.story_context_due` on the epic is one sentence rebuilt from the open rows, for example "3 children landed since the story folder was last updated: bd-a (#10), bd-b (#11), bd-c (#12)". It names at most ten children and then says "and N more". It is null when no row is open. The sentence is on the ticket row because `Lifecycle.view/2` is pure and reads only that row.

One function writes both, inside `WriterLock.transaction/3` (`repo/writer_lock.ex:69`) keyed by the epic. AshSqlite opens no transaction around an action, so without this two children landing together could lose one of the updates.

### 5.3 What counts as a landing

- A transition into `:verifying`, or into `:closed` with reason `:completed`, from a state that is neither. `:verifying → :closed` is therefore not a second landing. A child that fails verification, goes back to work and lands again is a new one.
- `:wont_do` and `:duplicate` closes do not count. A child that is itself an epic does not count.
- A landing before `story_context.bound_at`, or before the `parent_of` edge was created, does not count.
- The row goes to the nearest epic with a `story_context`, by the walk in §3.2. If two are equally near, both get one.

Two writers record landings, and the unique key makes them safe together:

1. A hook that runs after the transition commits. For a close it must run before `maybe_auto_close_parents/1` (`tasks/issue.ex:740`), and A3 tests that order.
2. `AttentionSweep`, which on each pass compares the transition log with the table and adds what a crash between commit and hook left out.

### 5.4 How it is shown

- The owner table (`@rows`, `tasks/lifecycle/attention.ex:130`) gets `:story_context_update_due`: owner coordinator, waiting on `:story_context_update`.
- `Attention.of/2` (`:183`) returns it for an epic that is not closed and has a `story_context_due`, with that sentence as the reason and `since: nil`. A stored cause and the other derived causes come first.
- `Attention.open_tickets/1` (`tasks/attention.ex:345`) also reads epics with a `story_context_due` in Backlog and Queued, and the board snapshot loads the new column (`board/snapshot.ex:377`).

The rest already works for derived causes. `AttentionSweep` announces the item once (`track/4`, `tasks/attention_sweep.ex:194`), which wakes the coordinator, and hands it to the operator after the usual limit of 4 hours by default (`over_limit/4`, `:117`). A later landing changes the sentence. It does not add an item, announce again or restart the clock.

### 5.5 How it is handled

There is no way to clear this today. `coordinator_inbox_clear` clears mailbox messages, the attention queue "has no read or clear state" (`mcp/tools/messaging.ex:74`), and `arb attention` takes no arguments. A3 adds a verb:

| Surface | Call |
|---|---|
| MCP | `story_context_updated {epic_id, children: [ids]}` or `{epic_id, all: true}`, with an optional `note` |
| CLI | `arb ticket story-updated <epic> --child <id>…` or `--all`, with an optional `--note "<text>"` |
| REST | `POST /api/issues/:id/story_updated` |
| Dashboard | **Mark handled** on the epic's page, for an item that has gone to the operator |

- It is for the coordinator and the operator. `RefinePolicy` denies it to refine and epic pair sessions.
- It marks the rows handled, rebuilds the sentence, and answers with every landing it marked and every one still open. A landing that arrived since the caller last looked is therefore visible in the answer.
- A child without an open row is an error that lists the open ones.
- When no row is left it clears an ownership hand-off made for this cause and runs `maybe_auto_close/1` (`tasks/issue.ex:2511`) again.

An epic pair session's Done does the same for the rows that were open when the session started, but only if it pushed at least one commit (§6.4).

### 5.6 Transitions, other causes and closing

| Event | Result |
|---|---|
| The epic changes state | The rows and the sentence are untouched, so the item stays. Only a hand-off to the operator is reset, as for every cause |
| The epic gets another cause | That one is shown. The reminder comes back when it clears; `ticket_show` lists the open rows all along |
| A child changes state again | Nothing is cleared. A new landing adds a row |
| All children are closed and the epic has `auto_close: true` | `maybe_auto_close/1` waits while a row is open, and the verb triggers it |
| Somebody closes the epic by hand | The item is gone. Reopening the epic shows unhandled rows again |
| `story_context` is removed | The sentence is cleared. Setting it again starts from a new `bound_at` |

---

## 6. Epic Pair Sessions (#1791)

### 6.1 Opening

`Pair.open/2` (`sessions/pair.ex:155`) sends an epic to its own path. The state rules stay: Backlog, Queued or Active. It refuses when:

- the epic has no `story_context` (`:epic_missing_story_context`), or its repo has no checkout;
- `origin/<ref>` does not exist (`{:story_branch_missing, ref}`). It never creates the branch, so a typo cannot start a new one;
- the branch is protected or its protection cannot be read (§6.3), or the repo has no usable push credential (§6.4). Asking now saves a session whose Done could not succeed;
- a refine session on the epic is live. A live pair session is reopened, as today (`sessions_live_issue_binding_index`);
- the server runs in pod mode, where no session can run (`sessions/pod_mode.ex:27`).

The worktree is on a branch of the epic's own, cut from `origin/<ref>` with that ref as its target. Checking out the story branch itself would fail whenever another worktree has it. A reused worktree without unpushed commits moves to the current tip.

The code repos are mounted read-only beside it (§2.5): the epic's `reference_repos`, or the workspace's other repos at their default branch (§9, question 4). A pair session runs Claude Code on the host without a jail, so the mounts are protected by `0444`/`0555` modes and the deny rule of §2.6.

### 6.2 Token (`:epic_pair` tier)

A pair session gets its ticket's worker token today (`Provisioning.mint_token/2`, `sessions/provisioning.ex:221`). An epic needs a clause of its own ahead of that one, and a new tier in `Archeto.MCP.Scope`:

- **Claims:** `workspace_id`, `issue_id` (the epic) and `session_id`, revoked when the session ends. `can_dispatch` is always false.
- **Reads:** the same set as `:refine`.
- **Writes:** `ticket_create` with a `parent_id` inside the epic's subtree; `ticket_update`, `ticket_update_progress`, `dep_add` and `dep_remove` through `authorize_subtree/2` (`mcp/tools.ex:1291`) and `authorize_subtree_edge/4`; `ticket_promote` inside the subtree (§9, question 5); `pair_done` for its own epic only.
- **Never:** `story_context` or `reference_repos` on the epic, `story_context_updated`, dispatching, closing, verifying, demoting, ranking, batch creation, opening or ending pair sessions, config, mail, alert and breaker tools.

`RefinePolicyTest` keeps failing the build when a tool has no decision, now for both tiers.

### 6.3 Which branches the server may push

Done pushes without ReviewGate and without a PR, so the server must know that the branch is unprotected. The forge's own refusal is not enough: an App or an admin can be on a bypass list, and a GitLab deploy key can be allowed to push to a protected branch.

The repo's default branch and the epic's target branch are refused first, without asking the forge. Then `BranchProtection.check/3` (new) answers `:unprotected`, `{:protected, why}` or `{:unknown, why}`. **Only `:unprotected` continues.** It is asked at open and again immediately before the push. Protected refuses with `{:protected_branch, ref, why}`, unknown with `{:branch_protection_unknown, ref, why}`.

`HostCredential.forge_token/3` (`worker/host_credential.ex:94`) has a token only for `github_app`, so the token depends on the credential kind:

| Push credential | Token that reads the protection |
|---|---|
| `github_app` | The App token, from `forge_token/3` |
| `token`, `gitlab_project_token`, `gitlab_bot_token` | The credential's own token (`HostCredential.token/1`, `:82`) |
| `deploy_key` (has no API token) | The workspace's merge token, `credentials_ref` (`mergers/github/config.ex:213`, `mergers/gitlab/config.ex:254`) |
| `legacy_operator` | The same merge token |

No token, a failed or denied request, and a remote that is neither GitHub nor GitLab are all `{:unknown, …}`, and the push is refused. There is no override in v1 (§9, question 8).

| Forge | Requests | Protected when |
|---|---|---|
| GitHub | The branch, and the rules that apply to it (`fetch_branch_rules/4`, `mergers/github.ex:2168`). Both must succeed | The branch says `protected`, or any rule other than `creation`, `deletion` or `non_fast_forward` applies. Those three do not restrict an ordinary push to an existing branch |
| GitLab | The branch | It says `protected`. A4 tests that a wildcard rule is reported |

### 6.4 What the session holds, and what Done does

**Credential.** `HostCredential.for_repo/3` (`worker/host_credential.ex:67`) answers `{:ok, nil}` for every plan that is not scoped. That includes a repo nobody configured, whose push would then run on the operator's credential. So open and Done ask `GitCredential.plan/3` (`worker/git_credential.ex:213`) themselves:

| Plan | Epic pair session |
|---|---|
| `:scoped` | Continue; push with that credential. If it cannot be read or minted, refuse, as `for_repo/3` already does |
| `:legacy` (somebody set `legacy_operator: true`) | Continue; push as the operator |
| `:unenforced`, or the `git_credential_missing` error | Refuse: `{:story_push_credential_missing, repo}` |

**In the session.** Archeto gives the session no push credential and tells its git not to look for one. Both `PairGuard` layers move to a deny-everything mode: the `pre-push` hook, which allows the ticket branch today (`sessions/pair_guard.ex:201`), refuses every push, and `deny_rules/1` (`:75`) denies every `git push`. The launch script applies the rules `HostCredential` uses for a push, without a token: an `ssh` command that offers no identity, an empty `credential.helper`, no agent socket, no askpass, no prompt. It cannot reuse that environment as it is, because `HostCredential` unsets `GIT_CONFIG_COUNT` (`worker/host_credential.ex:216`), which `PairGuard.git_env/1` needs to install the hook. The empty helper becomes a second `GIT_CONFIG_*` pair beside `core.hooksPath`. The script also blanks `GH_TOKEN`, `GITHUB_TOKEN` and `GITLAB_TOKEN` and points `gh` and `glab` at empty config directories. As a side effect, `git fetch` from a private remote does not work in the session.

**This is not a boundary.** The session is a process of the operator's own user on the host. It can undo its environment, read `~/.ssh` or ask the keyring, and deny rules are "the first layer, not the last" (`sessions/pair_guard.ex:18`). The same is true of every ticket pair session today. §7 records it as an accepted residual, and §9 question 7 asks the operator to confirm it.

**Done**, run by the server. A refusal changes nothing and leaves the session open:

1. The worktree is on the epic's branch, with nothing uncommitted.
2. Fetch `origin/<ref>`. Without any commit of its own the session ends with `route: :no_changes`; the story reminder stays.
3. Rebase onto `origin/<ref>`. A conflict is aborted and refused.
4. No commit contains injected agent config (`has_injected_config_in_commits?/2`, `worker/worktree.ex:1793`).
5. Every commit touches only paths under `story_context.path`. Commits are checked one by one, so a change that a later commit reverts is found too: `{:outside_story_context_path, files}`.
6. The credential plan and the branch protection are checked again.
7. `git push origin HEAD:refs/heads/<ref>` with the credential's environment, never forced, as `VisualBaselines.push/3` does (`worker/visual_baselines.ex:498`). It does not use the worker push path, which may use `--force-with-lease` (`worker.ex:11766`). If the remote moved in the meantime the push is refused, and Done can simply be run again.
8. The story reminder rows are marked handled (§5.5), a run is recorded (`kind: :implement`, `role: "epic_pair"`), and the session and its token end.

The pre-push recipe, the ReviewGate and the PR are skipped. This agrees with the direction of `bd-dx02fk` (#1379): sessions and workers hold no forge credential, and the server pushes.

---

## 7. Security and Threat Model

**What changes.** Three things are new. An agent reads text from other repositories; a server-side push happens without review, limited to one folder on one unprotected branch; and commands named on a ticket or in a repo file run during review.

| Surface | Threat | Mitigation | Accepted residual |
|---|---|---|---|
| **Reference mounts: writes** | A run changes a reference to mislead another ticket or damage the source repo | Each run has its own copy, built from git objects and never written back. Kernel-enforced read-only in every sandbox (§2.5) | A run without a sandbox on the host, which includes every Claude run there, can `chmod` any run's copy, as it can edit any worktree today (`docs/worker-security.md`). Podman or cluster placement closes this |
| **Reference mounts: content** | Files silently missing; a path or link that escapes; a tree that fills the disk | Exact committed bytes, the rules and caps of §2.3 applied on the primary, and a report in the prompt. The seed script checks again | A reference that uses LFS or submodules is incomplete, and says so |
| **Reference mounts: configuration** | A reference repo ships skills, plugins or instruction files that the agent's CLI picks up | No adapter gets `--add-dir`. References reach the agent as a path and as text only (§2.6) | The text can still try to instruct the agent, like any file it reads |
| **Reference mounts: disclosure** | Text from a private repo ends up in another repo's PR | Only the coordinator, the operator and refine or epic pair sessions can set references, and only to the same workspace's `repo_paths` | The agent can still quote what it reads. Do not reference a private repo from a ticket whose PR is public |
| **Checks: weakened** | A worker edits, removes or marks green an item in the repo file | Ticket checks are not writable by workers. Changed commands are not executed by default. The append-only rule compares with the merge-base. Status fields are ignored | With the append-only rule off, a changed item is shown to the reviewer but does not block |
| **Checks: edited test** | The command stays the same, and the worker edits the test it runs | `inputs` names the changed files, and the reviewer must read their diff (§4.2). A reviewer is always required | The branch's code decides its own exit status. A pass is evidence, not proof |
| **Checks: hostile command** | A command steals secrets, reaches the network or changes the host or the forge | Runs only in the B0 sandbox: no network, no credentials, read-only source. No fallback without a sandbox. Output is capped, redacted, marked as untrusted in prompts and not posted to the PR | A kernel or container escape, as for every sandboxed run |
| **Human items: bypass** | A coordinator or a retry loop merges without the person | Asked on every merge path, including `direct`. Only an operator can accept. A failed read holds the merge | A person can merge at the forge |
| **Epic pair: token** | The session edits unrelated tickets, starts workers or moves the story binding | The `:epic_pair` tier of §6.2, limited to the epic's subtree and revoked with the session | Reads cover the whole workspace, as for `:refine` |
| **Epic pair: server push** | Done pushes to `main`, pushes code, or overwrites someone's work | Refuses the default, protected and unreadable branches, any path outside the story folder, a missing credential, and any forced push (§6.3, §6.4) | What lands in the story folder is not reviewed. That is the purpose of the feature, and why the folder cannot be the repo root or a CI directory |
| **Epic pair: ambient credentials** | The session pushes with the operator's own SSH key, `gh` login or keyring | The hook, the deny rules and the stripped environment stop accidents and ordinary attempts (§6.4) | **They do not stop a determined process**, because the session runs as the operator's user. Same exposure as ticket pair sessions today. Only a jailed or containerized session would remove it (§8.3) |

---

## 8. Recommended Cut, Order and Dispositions

### 8.1 One epic, seven children, two tracks

```
Track A:  A1 → A2 → A3 → A4      reference mounts, then story context, then epic pair
Track B:  B0 → B1 → B2           offline runner, then checks, then human items
```

A1 and B0 can start at once. The tracks do not depend on each other.

One PR for everything would touch schemas, dispatch, the jail, podman, the node protocol, the pod spec, the seed script, the agent adapters, the ReviewGate, attention, sessions and token scopes. Three splits carry most of the weight:

- **A1 / A2** separates resolving and building a tree from the node and pod transport.
- **B0 / B1** separates the sandbox, which can be tested without the ReviewGate, from the review logic.
- **B1 / B2** separates running commands from the merge hold.

Under the difficulty rubric in `apps/archeto/priv/coordinator_skills/triage-and-file.md`, which takes the highest of its axes, each of the seven is D3: cross-cutting or correctness-critical, with the design settled here. A1 with A2, or B0 with B1, would be D4.

### 8.2 Existing tickets

| Ticket | GitHub | Disposition | Why |
|---|---|---|---|
| `bd-6hu632` | #1788 | **Rewrite as A1**, move under the epic, D3 | Keeps the model, resolving, building, local placements, adapters and reviewer parity. Node and pod transport moves to A2 |
| `bd-2jtoqw` | #1789 | **Rewrite as A3**, move under the epic, D3, blocked by A1 and A2 | Reuses the mounts. The reminder becomes a derived cause with its own table. Drops the worker-proposed `where_it_stands.md` (§8.3) |
| `bd-mag0uy` | #1790 | **Rewrite as B1**, move under the epic, D3, blocked by B0 | The sandbox moves to B0 and human items to B2. The flag is `--acceptance-checks`, because `--acceptance-file` is taken |
| `bd-3u5jb2` | #1791 | **Keep and update as A4**, move under the epic, D3, blocked by A3 | Adds the token tier, the credential and protection rules, and the exact order of Done |

A2, B0 and B2 are new.

### 8.3 What we recommend not building

1. **Worker-proposed `where_it_stands.md` files** (optional item in #1789). They assume a file name and whole-file replacement, which goal 3 rules out. Workers already report in notes and PR descriptions.
2. **Clones or worktrees as reference mounts.** They bring `.git` to guard in every sandbox and cannot be shared with pods.
3. **Jailed or containerized pair sessions.** This is separate infrastructure for all pair sessions. It is also the real fix for the ambient-credential residual in §7.
4. **Trusting pass or fail values in a repo file.** Only a live run counts.
5. **An override for protected or unreadable story branches in v1.** Refusing is the safe start (§9, question 8).
6. **A red baseline supplied by the author.** Nothing could check it. The history of real rounds shows red to green.

### 8.4 Proposed tickets

#### Epic (new)

- **Title:** Story-level planning support: reference mounts, epic story context, command-verified acceptance, epic pair sessions
- **Type:** `epic` · **Priority:** P2 · **auto_close:** `true`

#### A1 · rewrite of `bd-6hu632`

- **Title:** Read-only reference repos on tickets: resolve, pin and mount on host and local podman
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. Cross-cutting: schema, dispatch, jail, podman, the agent adapters and ReviewGate parity.
- **Blocked by:** nothing
- **Acceptance:**
  - [ ] Migration 1 adds `issues.reference_repos` and `worker_runs.reference_refs` and nothing else. MCP, CLI and REST read and write `reference_repos`, and `ticket_show` returns `effective_reference_repos`, including entries inherited from epics. Two equally near epics that disagree refuse dispatch.
  - [ ] Dispatch fetches each ref with the server's git environment, pins the commit and stores it on the run. Unknown repo, failed fetch, missing path, unsafe path and too-large trees each refuse with their own typed error before a slot, run row or container exists. All but the failed fetch reach the coordinator on the first failure.
  - [ ] One test repo with an `export-ignore` file, an `export-subst` file, an `eol=crlf` file, an `ident` file, a symlink inside the tree, a symlink pointing out of it, a submodule and an LFS pointer gives a mount that follows the table in §2.3: every regular file has its committed bytes, and links, submodules and pointers are listed in the report and in the prompt.
  - [ ] The mount cannot be written in the jail, in Codex's `:auto` sandbox and in podman, proven by a write that fails in each. No adapter passes `--add-dir`. Claude gets the settings entry and the deny rule. A `:strict` agy worker can read the mount, checked live with the pinned CLI.
  - [ ] A reference repo with `.claude/skills`, `.claude/agents`, a plugin in `.claude/settings.json`, `CLAUDE.md` and `.agents/skills` adds nothing to the configuration of the run that mounts it.
  - [ ] Reviewers, fix rounds and resumes mount the implementer's SHAs after the ref has moved. A resumed session finds its mounts at the paths its transcript names.
  - [ ] Mounts are removed when the run ends, and the sweeper removes those left by a crash.
  - [ ] A run with references that would be placed on a node or pod is refused with a typed error until A2 lands.
  - [ ] Tickets without references are dispatched exactly as today.

#### A2 · new

- **Title:** Reference mounts on machine nodes and cluster pods
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. Spans the run spec, the authenticated download route, the pod channel, the pod spec and the seed script, and is security-sensitive.
- **Blocked by:** A1
- **Acceptance:**
  - [ ] `RunSpec` and `PodSpec` accept the `"reference"` mount kind and refuse a bad name, SHA, subpath or path, and more than 16 of them.
  - [ ] The primary serves an archive only to the node that holds the run and only for a reference pinned for that run. `PodPlug` relays it only under the pod's `control` certificate.
  - [ ] The A1 test repo gives an identical tree (paths, bytes and modes) on the host, in podman, on a machine node and in a pod. A run that works on the host is never refused by the seed step.
  - [ ] An archive that was tampered with to contain a symlink, or that is truncated, stops the pod before the agent starts.
  - [ ] The worker container mounts each reference `readOnly`, the snapshotter does not mount it, and no reference appears in a checkpoint.
  - [ ] A1's refusal for remote placement is removed. Runs without references produce the same spec and pod as today.

#### A3 · rewrite of `bd-2jtoqw`

- **Title:** Epic story context: mounted planning folder and "story context update due"
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. A new table and a derived attention cause that must catch every landing path on two databases and work with auto-close.
- **Blocked by:** A1, A2
- **Acceptance:**
  - [ ] Migration 2 adds `issues.story_context`, `issues.story_context_due` and the table `story_context_updates`.
  - [ ] `story_context` is accepted on epics only, and refused for the default branch, the repo root and CI directories. Children inherit it from the nearest epic; two equally near epics that disagree refuse dispatch.
  - [ ] Implementer, reviewer and fix rounds mount the folder at one pinned SHA, and the prompt says to read it first.
  - [ ] Three children landing on an epic in **Backlog** give one attention item that names all three. The same holds in Queued and Active. Two children landing at the same moment lose neither, on SQLite and on Postgres.
  - [ ] Landings through the merge queue, the Watchdog, a merge at the forge, a `direct` merge and a manual close are each recorded once. `:verifying → :closed` adds nothing; landing again after a failed verification does; `:wont_do` and `:duplicate` do not. A landing whose hook never ran is added by the next sweep.
  - [ ] The item survives every transition of the epic, gives way to a stored cause and comes back after it, and goes to the operator after the configured limit.
  - [ ] `story_context_updated` works through MCP, CLI, REST and the epic's page for some children or all, returns what it handled and what is open, and rejects a child without an open row. Refine sessions and workers are denied. Clearing the inbox does not clear the item.
  - [ ] An `auto_close` epic whose last child closes waits for the open rows and closes when they are handled.
  - [ ] Epics without `story_context` behave exactly as today.

#### A4 · update of `bd-3u5jb2`

- **Title:** Epic pair sessions on the story branch, pushed by the server
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. Security-sensitive: a new token tier and a server push without review.
- **Blocked by:** A3
- **Acceptance:**
  - [ ] Opening works on an epic with a `story_context` and refuses each case in §6.1 with its own message. The code repos are mounted read-only.
  - [ ] The `:epic_pair` tier can create, edit and order children inside the epic's subtree and nothing else. It cannot dispatch or change the story binding, and it stops working when the session ends.
  - [ ] Protection is tested for all five credential kinds and `legacy_operator`, for a classic rule, a ruleset and a GitLab wildcard rule. Protected and unknown both refuse, at open and immediately before the push. No token, a denied request and an unsupported forge count as unknown.
  - [ ] Open and Done refuse when the repo has neither a scoped credential nor an explicit `legacy_operator: true`. A test shows that an unconfigured repo is never pushed with the operator's credential.
  - [ ] The session's launch script exports no push credential and every variable listed in §6.4, and the hook refuses a push to any ref. The accepted residual is documented in `docs/worker-security.md`.
  - [ ] Done follows the order in §6.4. Commits outside the folder are refused even when a later commit reverts them. A moved remote refuses without force. A session without commits ends cleanly and leaves the reminder. A push marks as handled only the rows that were open when the session started.
  - [ ] Pair sessions on ordinary tickets behave exactly as today.

#### B0 · new

- **Title:** Offline, credential-free command runner for host, podman and cluster
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. A security boundary with three backends, and a new kind of cluster run.
- **Blocked by:** nothing
- **Acceptance:**
  - [ ] `OfflineCommand` returns exit status, output and duration, or `{:unavailable, reason}`, on the host jail, podman, a machine node and a cluster pod.
  - [ ] On each backend a test command that opens a connection fails, one that lists the environment and the usual credential paths finds no secret, one that writes to the source tree fails, and one that writes to `_build` succeeds.
  - [ ] When bubblewrap is not usable the host backend always answers `{:unavailable, :no_sandbox}`. No setting changes that, and a test asserts that the command was not run.
  - [ ] A command that exceeds its limit is stopped together with its children, and nothing is left behind: process, container, pod or temp directory.
  - [ ] A repo with test services works on podman and in a pod, and is `unavailable` in the host jail.
  - [ ] `arb server doctor` says whether the runner works on this host. `run_tests` and the pre-push gate behave exactly as today.

#### B1 · rewrite of `bd-mag0uy`

- **Title:** Command-verified acceptance checks in the ReviewGate
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. Changes the verdict path and round accounting of the ReviewGate.
- **Blocked by:** B0. It touches the same guard as #1601 (`bd-wnmi62`); whichever lands second adapts.
- **Acceptance:**
  - [ ] Migration 3 adds the three `issues` columns and `review_gate_rounds.check_results`. The CLI flag is `--acceptance-checks`; `--acceptance-file` is unchanged.
  - [ ] Checks run through B0 at the head under review before every reviewer round, including conflict reviews. Each result stores the fields in §3.1.
  - [ ] A failed command goes to the implementer with command, `cwd`, exit code and output, and blocks APPROVE with either value of `short_circuit_failed_verify`.
  - [ ] An `unavailable` check is retried twice and then parks the ticket as `:instrument_unavailable`. No implementer and no reviewer is started, and the round counter does not change. Waiting for a free node is not `unavailable`. A second timeout counts as a failure.
  - [ ] The append-only rule compares with the merge-base. An item added on the target after the branch was cut is not reported; an item changed, removed or duplicated on the branch is.
  - [ ] With `trust_branch_verify_commands: false` a new or changed branch command is not executed and the reviewer is told to judge the item. With `true` it runs in the same sandbox.
  - [ ] When the command is unchanged and the test file it names is edited, the result says `inputs: changed` with the path, and the reviewer's prompt asks for a review of that diff.
  - [ ] Red to green is shown from earlier rounds, and a check that never failed says so. Failed checks never lead to `:unaddressed_findings` or to a false `VERIFICATION: PARTIAL`.
  - [ ] Checks are refused in a workspace that does not require review, and a ticket that completes after review was turned off lists the checks that did not run. `human: true` on a ticket is refused until B2 lands.
  - [ ] Tickets with only markdown acceptance are reviewed exactly as today.

#### B2 · new

- **Title:** Human acceptance items: hold the merge until an operator answers
- **Type:** `feature` · **Priority:** P2 · **Difficulty:** D3. Correctness-critical: a hold on every merge path, with a new decision on three surfaces.
- **Blocked by:** B1
- **Acceptance:**
  - [ ] A `[HUMAN]` line counts as accounted for and does not trigger `:unmet_criteria`, `:missing_criteria` or a partial verification.
  - [ ] A ticket with an unanswered human item is not merged by the Watchdog, the merge retry, the merge queue or a `direct` completion. A test per path shows no merge call, no failure count, no page and no timeout while it waits, and that other tickets in the queue still merge.
  - [ ] The operator sees `:awaiting_human_acceptance` with the items once the merge is otherwise ready. The hold survives a server restart.
  - [ ] Accept, send back and reject work through the ticket page, MCP, CLI and REST with the effects in §4.4. A coordinator token can send back, but cannot accept or reject.
  - [ ] After an acceptance the ticket merges with the workspace's own `auto_merge` setting. On a manual lane it then waits as `:awaiting_manual_merge`.
  - [ ] An acceptance survives a clean sync with the target and is void after any other new commit.
  - [ ] The guard is registered in `reviews/guard_registry.ex` and `docs/review-coverage-and-guard-policy.md`.
  - [ ] Tickets without human items merge exactly as today.

---

## 9. Open Operator Questions

These need an operator's decision. The design works with the recommended answer to each, and none is assumed to be settled.

1. **Verification pods on `cluster_only` (B0, B1).** Is one extra short-lived pod per review round acceptable? It has no network and no credentials. *Recommended: yes.* The alternative is to have no command checks on cluster-only installs, because the primary has no sandbox there.
2. **Commands added on the branch (B1).** Should `review.trust_branch_verify_commands` ship as `false`? *Recommended: yes.* New and changed branch commands are then not executed, and the reviewer judges those items. With `true` they run in the sandbox. That suits teams whose workers write their own checks.
3. **When a human item is checked (B2).** Before the merge, as designed, or after it in `:verifying`, like `verify_after_deploy`? *Recommended: before.* The cost is that a finished PR waits for a person, and on a `direct` repo a worker slot waits with it.
4. **Default references for an epic pair session (A4).** When the epic names none, should the session get all other repos of the workspace at their default branch? *Recommended: yes.* The alternative is to require an explicit list.
5. **`ticket_promote` in an epic pair session (A4).** May the session promote children out of Backlog? *Recommended: yes*, as in a refine session. The alternative is that the coordinator promotes them.
6. **More triggers for the story reminder (A3).** Only landings, or also changes to a child's scope and dependencies? *Recommended: only landings*, to keep it quiet.
7. **Ambient credentials in epic pair sessions (A4).** Is the residual in §7 acceptable for v1, on the same terms as ticket pair sessions today? *Recommended: yes.* The alternative is to wait for jailed or containerized sessions.
8. **Exceptions for story branches (A4).** Should an operator be able to allow a branch that is protected on purpose, or whose protection cannot be read? *Recommended: not in v1.* Without it, epic pair sessions do not work on such branches or on forges other than GitHub and GitLab.
