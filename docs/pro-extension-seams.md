# Core/Pro Extension Seams — Inventory and Gaps

**Status:** Current reference, refreshed against `main` at `cd10bf2ab` (2026-12-19). The seam inventory (§1, §2) and the gap analyses (§5, §6) are still the design record; the "Status at `cd10bf2ab`" section below says which of them have since been built, which are still open, and which TEAM tickets (T1, T2, T6) add the rest.
**Companion to:** [Licensing Model](licensing-model.md) (the core licence, the paid tier and the tier boundary policy).
**Baseline:** the analysis in §0 to §7 was written against `main` at `a99a3735` (2026-09-23), and its `file:line` citations are at that commit, relative to `apps/archeto/lib/archeto/` unless they start with `apps/`, `docs/`, or `test/`. **Current baseline: `cd10bf2ab`.** Line numbers may have drifted; the status table in "Status at `cd10bf2ab`" is the source of truth for what exists today.

This document does **not** decide what goes into the paid tier. It records where the *hinges* are, so that moving a capability is cheap in either direction.

---

## Status at `cd10bf2ab`

Each "seam work" item in §7 and each finding in §0 (numbered 0.1 to 0.6) is classified as **Exists** (built, verified on main), **Open** (still true), or **TEAM Tn** (planned by that ticket).

| Item | Status | Evidence on `cd10bf2ab` |
|---|---|---|
| §7.1 Open registration (`Archeto.Extension`, `Archeto.Extensions`) | **Exists** | `extension.ex`, `extensions.ex`, `extensions/core.ex`; core adapters register through the same path. Details in §4.5. |
| §7.2 Actor and auth plug slot (RBAC/SSO groundwork) | **Partly exists; rest TEAM T1** | `Archeto.Actor` (`actor.ex`) exists and is threaded through writes, but it is attribution only: nothing authorizes on it and there is no users table. Users, roles and SSO are TEAM T1. |
| §7.3 Persisted-atom `one_of` → registry validation (`Issue.tracker_type`, `Session.provider`) | **Exists** | `Archeto.Extensions.RegisteredAtom` (`extensions/registered_atom.ex`) validates against the registry. `Issue.tracker_type` uses it (`tasks/issue.ex:1483`, `constraints seam: :tracker`), as does `Session.provider` (`sessions/session.ex:469`, `seam: :session_provider`). |
| §7.4 `Usage.Attributor` write hook | **Exists** | `usage/attributor.ex` (default `Attributor.Default`; selected with `config :archeto, :usage_attributor`). Team-level reporting on top of it is TEAM T2. |
| §7.5 `prepare/2` callbacks on `Agent`, `Tracker`, `Merger` | **Exists** | `@callback prepare` in `agents/agent.ex`, `trackers/tracker.ex`, `mergers/merger.ex`. |
| §7.6 `Quota.Gate` board-hold callback, demoted global override | **Partly exists** | The global `:gate` override is demoted and `quota.gate` selection exists (§4.5). A `board_hold` callback was not found on `Quota.Gate` at this commit: **Open**. |
| §7.7 Single routing decision and real ledger snapshot for `Routing.Policy.choose/3` | **Exists** | `agents/routing.ex` `decide/3` makes one decision per dispatch, `Dispatch` threads it as `:routing_choice` (`worker/dispatch.ex:2453`), and `ledger_snapshot/1` supplies a real snapshot. The "always empty" and "called several times" findings in §2.5 are stale. Missing inputs (repo, role) and an account-level output remain open. |
| §7.8 `MCP.Catalog` reads `Extension.mcp_tools/0` | **Exists** | `mcp/catalog.ex` merges `Archeto.Extensions.mcp_tools()` into `visible/1`, `fetch/1` and `call/3`; `all/0` stays static by design. §5's "No" is **stale**. |
| §7.9 Audit sink and `Retention.Policy` | **Partly exists; rest TEAM T6** | `Events.Retention.Policy` exists (`events/retention/policy.ex`), and `Events.broadcast/3` emits `[:archeto, :events, :broadcast]` telemetry (`events.ex`). There is no `Audit.Sink` behaviour or export: audit export is TEAM T6. |
| §7.10 `Workspace.ConfigPolicy` hook | **Exists** | `tasks/workspace/config_policy.ex`, invoked from `ValidateConfig` (`tasks/workspace/changes/validate_config.ex`). Merge-policy content on top is TEAM T2. |
| §7.11 `Pricing` behaviour | **Exists** | `pricing.ex` (default `Pricing.Default`; selected with `config :archeto, :pricing`). |
| §7.12 Documentation fixes | **Done** | `licensing-model.md` was rewritten as current state only; `docs/provider-account-design.md` now marks `Workflows.QuotaGate` as deleted (historical notes at its lines 364, 367, 511). |

### Stale items from the original findings (§0, findings 0.1 to 0.6)

| Finding | Now |
|---|---|
| Finding 0.1 "none of the six can accept an implementation from outside the umbrella" | **Stale.** Registries are open through `Archeto.Extensions` (§4.5). |
| Finding 0.2 `get_env/3` should not become the mechanism | **Still the design.** Registration is install-global config, selection is per workspace. |
| Finding 0.3 "16 `@callback` modules" | **Stale count.** There are now more behaviours (for example `Extension`, `Pricing`, `Usage.Attributor`, `ConfigPolicy`, `Events.Retention.Policy`, `Quota.Gate.Snapshot.Source`); the §1 table is the 2026-09-23 classification and was not re-run. `Workflows.QuotaGate` stays deleted. |
| Finding 0.4 `MCP.Catalog` cannot admit external tools | **Stale** (§7.8 above). |
| Finding 0.5 `Quota.Gate` wrong shape for a paid gate | **Partly fixed**; the board-hold callback is still open (§7.6 above). |
| Finding 0.6 `Routing.Policy` wrong shape | **Mostly fixed** (§7.7 above): single decision and real ledger. Richer inputs and account output are still open (§2.5). |

### What TEAM tickets add

* **TEAM T1:** users, roles and SSO (the Team-tier "users and SSO" feature), building on `Archeto.Actor`. Closes the §6 RBAC row.
* **TEAM T2:** merge policy and team-level usage reporting, using `ConfigPolicy` and `Usage.Attributor`.
* **TEAM T6:** audit export, using the retention and telemetry hooks. Closes the §6 audit row.

The seams are for the paid tier described in [Licensing Model](licensing-model.md): the private repository and licence-keyed bundle load through `Archeto.Extensions`.

---

## 0. Headline findings

1. **The decision record's premise, "clean extension seams are already established", is half true.** Five of the six named behaviours are genuine policy seams, and four of those already select an implementation **per workspace**. But **none of the six can accept an implementation from a package outside the umbrella.** Every registry is a closed, compile-time `@adapters` / `@policies` map. Several also have hard-coded `case` statements beside them that seed per-adapter config outside the behaviour. A Pro package today cannot add a tracker, merger, agent, routing policy, or quota gate without editing core.
2. **The `Application.get_env/3` module-swap idiom is not how the policy seams resolve, and it should not become how they do.** It is install-global. For the policy seams it is used only by `Quota.Gate`, where a global override *beats* every workspace. The per-workspace half of the problem is already solved by `workspace.config` keys. The missing half is **open registration**, and it can stay install-global (§4).
3. **There are now 16 `@callback` modules, not 17.** `Archeto.Workflows.QuotaGate` was deleted with the Conductor in `a05a2403` (#1965, 2026-09-22). `Archeto.Quota.Gate` is the one and only quota policy seam (§3).
4. **`Archeto.MCP.Catalog` cannot admit tools from an external package. The answer is no** (§5).
5. **`Quota.Gate` has the wrong shape for a Pro gate:** the board's promotion gate bypasses the resolved module (§2.6).
6. **`Routing.Policy` has the wrong shape for a Pro policy:** it is fed an always-empty ledger and is called several times per dispatch (§2.5).

---

## 1. Classification of every `@callback`-defining module

Each module is classified as one of:

* **Seam:** a genuine policy seam; a Pro implementation is plausible.
* **Internal:** not a seam; it exists for testing or for polymorphism within core.
* **Uncertain:** could go either way; the reason is given.

| # | Module | File | Class | One-line reason |
|---|---|---|---|---|
| 1 | `Archeto.Agents.Agent` | `agents/agent.ex` | **Seam** | An adapter for an enterprise model gateway or another vendor's CLI is a plausible Pro deliverable, and selection is already per workspace (`config["agent"]["type"]`, `agents.ex:57-58`). |
| 2 | `Archeto.Trackers.Tracker` | `trackers/tracker.ex` | **Seam** | Enterprise trackers (Azure DevOps, ServiceNow, Jira DC with SSO) are the textbook paid adapter, and selection is per workspace (`trackers.ex:332`). |
| 3 | `Archeto.Mergers.Merger` | `mergers/merger.ex` | **Seam** | Additional forges (Bitbucket, Azure Repos, Gerrit) and merge-train strategies are plausible paid adapters, and selection is per workspace (`mergers.ex:36`). |
| 4 | `Archeto.Sessions.Provider` | `sessions/provider.ex` | **Internal** | Two callbacks (`command/1`, `env/1`) naming the CLI that runs in a coordinator tmux pane. It is a per-provider companion of `Agents.Agent` and encodes no policy. The decision record's description ("PTY/terminal and process launch providers") overstates it. |
| 5 | `Archeto.Agents.Routing.Policy` | `agents/routing/policy.ex` | **Seam** | "Which model for which task" is the most obviously sellable policy, and selection is per workspace (`config["routing"]["policy"]`, `agents/routing.ex:63-72`). |
| 6 | `Archeto.Quota.Gate` | `quota/gate.ex` | **Seam** | Quota and budget policy at the single dispatch choke point; a stricter or budget-denominated gate is plausible Pro. |
| 7 | `Archeto.Workflows.QuotaGate` | *(deleted)* | **Internal** | Removed in `a05a2403` (#1965). It was the Conductor-only concurrency clamp layered over `Quota.Gate`'s shared helpers (§3). |
| 8 | `Archeto.Workflow` | `workflow.ex` | **Internal** | A step DSL for core-defined workflows (`Workflows.Work`, `CodeReview`, `ReviewReply`). Callers name the module directly (`reviews/external_review.ex:677`, `worker/dispatch.ex:1306`), and there is no registry. |
| 9 | `Archeto.MCP.AgentConfig` | `mcp/agent_config.ex` | **Internal** | A per-agent-CLI writer for the `.mcp.json`-style config file. It is a companion of `Agents.Agent` with a closed map (`mcp/agent_config.ex:23`). |
| 10 | `Archeto.Sessions.Runner` | `sessions/runner.ex` | **Internal** | Its moduledoc says it is "the test seam as well" for the `systemd-run`/`tmux` shell-outs. The only real implementation is `Runner.Host`. |
| 11 | `Archeto.Sessions.Terminal` | `sessions/terminal.ex` | **Uncertain** | A test seam today (`Terminal.Tmux` plus a stub), but it is the only abstraction behind which a remote or containerized session host could sit. A hosted or multi-host tier would need exactly that. It is resolved install-global (`sessions.ex:619-621`). |
| 12 | `Archeto.Workflows.PatrolServer` | `workflows/patrol_server.ex` | **Internal** | A `use` scaffold sharing GenServer plumbing between the in-tree patrols. It is code reuse, not a plug point. |
| 13 | `Archeto.Workflows.MergeQueue.AutoResumeDispatcher` | `workflows/merge_queue/auto_resume_dispatcher.ex` | **Internal** | A behaviour that implements itself (`@behaviour __MODULE__`, :45). It is swapped only through `Watchdog` opts so tests do not spawn workers (`worker/watchdog.ex:369,1033`). |
| 14 | `Archeto.Workflows.MergeQueue.ConflictResolver` | `workflows/merge_queue/conflict_resolver.ex` | **Internal** | It implements itself (:65) and is swapped via opts or `:merge_queue_conflict_resolver` (`workflows/merge_queue.ex:397-401`) for tests. The resolution intelligence lives in the spawned worker's prompt, not here. |
| 15 | `Archeto.Workflows.MergeQueue.FixPassDispatcher` | `workflows/merge_queue/fix_pass_dispatcher.ex` | **Internal** | It implements itself (:58) and is swapped only via the `Watchdog` `:fix_pass_dispatcher` opt (`worker/watchdog.ex:327,836`). |
| 16 | `Archeto.Workflows.MergeQueue.ReviseDispatcher` | `workflows/merge_queue/revise_dispatcher.ex` | **Internal** | It implements itself (:49) and is swapped via opt or `:merge_queue_revise_dispatcher` (`workflows/merge_queue.ex:407-411`) for tests. |
| 17 | `Archeto.Workflows.ReviewGateFixRoundDispatcher` | `workflows/review_gate_fix_round_dispatcher.ex` | **Internal** | It implements itself (:68). Its `impl/0` global `get_env` (:135) exists "so the test environment … can swap the implementation" (:130-131). |

**Tally:** 5 seams, 1 uncertain, 11 internal. `Agents.Agent`, `MCP.AgentConfig` and `Sessions.Provider` (plus a quota-snapshot normalizer, §2.1) form one **provider bundle**. Adding an agent CLI means implementing all of them, so they must open together even though only `Agent` is classed as the seam.

---

## 2. The six named seams: callbacks and sufficiency

For each seam: the callbacks as defined today, and whether an alternate implementation shipped from *outside the umbrella* could work with them unchanged. The answer is **no** for all six, because none has open registration (§4). The rest of each entry covers what else is missing.

### 2.1 `Archeto.Agents.Agent`: 13 callbacks (7 optional)

* **Required:**
  * `default_argv/2`
  * `init_session/1`
  * `parse_line/2`
  * `done_sentinel/0`
  * `usage_attrs/1`
  * `provider/0`
* **Optional:**
  * `spawn_env/1`
  * `resolved_model/1`
  * `security_enforced?/0`
  * `auth_probe_argv/1`
  * `async_tool_instruction/0`
  * `async_tool_instruction/3`
  * `async_arm_signature/0`

**Verdict: not sufficient.** The spawn, parse and usage contract is sound. What's missing:

* **Closed registration:**
  * `@adapters` (`agents.ex:42-46`)
  * `@valid_agent_types` (`agents.ex:48`), which config validation reads (`tasks/workspace/changes/validate_config.ex:203`)
  * the hard-coded fallback list (`agents.ex:201,210`)
* **Config seeding is outside the behaviour.** `Agents.prepare/2` calls `Claude.Config`, `Gemini.Config` and `Codex.Config.put_active/2` by name (`agents.ex:253-258`). It needs an optional `prepare(workspace, role)` callback.
* **An undeclared contract.** `splice_prompt/2` is probed with `function_exported?` (`worker.ex:3771,4267`) and implemented by all three adapters, but it is not a `@callback`.
* **Companion registries keyed by the provider atom.** A new agent must also land in each of these:
  * `MCP.AgentConfig`'s `@adapters` (`mcp/agent_config.ex:23`)
  * `Sessions.Provider`'s `@adapters` (`sessions/provider.ex:38`) and the `Session.provider` `one_of` (`sessions/session.ex:114,380`)
  * `Quota`'s `@provider_codes` (`quota.ex:162`)
  * a `Quota.Gate.Snapshot.normalize/2` clause per quota table (`quota/gate/snapshot.ex:111-169`)

  Without the last two, a Pro agent's dispatches are never quota-gated. Neither has a callback.

### 2.2 `Archeto.Trackers.Tracker`: 22 callbacks (9 optional)

* **Required:**
  * `fetch/1`
  * `transition/2`
  * `update_fields/2`
  * `link_for/1`
  * `parse_ref/1`
  * `list_transitions/1`
  * `list_open/1`
  * `create/1`
  * `current_user/0`
  * `assignees/1`
  * `issue_status/1`
  * `extract_title/1`
  * `extract_description/1`
* **Optional:**
  * `extract_priority/1`
  * `extract_difficulty/1`
  * `extract_issue_type/1`
  * `add_remote_link/3`
  * `add_comment/2`
  * `gating_fields/2`
  * `check_prior_claim/1`
  * `signal_claim/3`
  * `search_by_title/1`

**Verdict: the operational surface is sufficient; the wiring is not.**

* **No workspace argument on any callback.** Adapters read per-process config seeded by hard-coded `case`s:
  * `Trackers.prepare/2` (`trackers.ex:82-93`)
  * `prepare_with_repo/3` (`trackers.ex:117-131`)
  * `do_with_workspace/3` (`trackers.ex:404-409`)

  A Pro tracker has no way to receive its config. It needs an optional `prepare(workspace, repo)` or `with_workspace/2` callback.
* **Closed registration:**
  * `@adapters` (`trackers.ex:27-34`)
  * `valid_tracker_types` in config validation (`validate_config.ex:81`)
* **The tracker type is persisted.** `Issue.tracker_type` is an Ash attribute with a compile-time `one_of: @tracker_types` (`tasks/issue.ex:81,713,725`). A new type is a resource-constraint change, not just a registry entry.

### 2.3 `Archeto.Mergers.Merger`: 22 callbacks (11 optional)

* **Required:**
  * `open/4`
  * `get/1`
  * `merge/2`
  * `close/1`
  * `add_comment/2`
  * `request_review/2`
  * `link_for/1`
  * `get_diff/2`
  * `post_inline_comment/3`
  * `submit_review/4`
  * `list_review_feedback/1`
* **Optional:**
  * `update_branch/1`
  * `ancestor?/3`
  * `failing_check_logs/1`
  * `rerun_ci/2`
  * `ref_for_pr/2`
  * `list_open/0`
  * `list_open_review_threads/1`
  * `reply_to_review_comment/4`
  * `resolve_review_thread/3`
  * `list_required_check_failures/1`
  * `batch_pr_signals/1`

**Verdict: not sufficient.**

* **Config seeding is hard-coded.** The same shape as trackers: `Mergers.prepare/1` (`mergers.ex:80-88`) and `prepare_with_repo/2` (`mergers.ex:141-151`).
* **Closed registration:**
  * `@adapters` (`mergers.ex:24-28`)
  * `@valid_merger_strategies` (`tasks/workspace.ex:60`)
* **GitHub coupling outside the behaviour.**
  * `reviews/pr_state.ex:207` special-cases `Mergers.Github`.
  * `Mergers.Github.RepoResolver` is used directly by dispatch and the patrols (`worker/dispatch.ex:65`, `workflows/review_patrol.ex:338`, `workflows/pr_patrol_supervisor.ex:62`).

  A non-GitHub Pro merger would get the core lifecycle, but not PR/review patrol. There is no `resolve_repo` callback.

### 2.4 `Archeto.Sessions.Provider`: 2 callbacks

* `command/1`
* `env/1`

**Verdict: sufficient for what it does, and what it does is small.**

* Closed map: `@adapters` (`sessions/provider.ex:38`).
* Closed attribute: `Session.provider` `one_of` (`sessions/session.ex:380`).
* The credential path is described as out-of-band (a "per-session config dir", moduledoc), with no callback for it.

It is not a seam on its own (see §1 row 4). It opens as part of the provider bundle.

### 2.5 `Archeto.Agents.Routing.Policy`: 1 callback

* `choose(task, workspace, ledger_snapshot) :: %{type: atom(), config: map()}`

**Verdict: wrong shape for an advanced (Pro) policy.**

* **The ledger input is always empty.** Every call site passes `%{}`:
  * `worker/dispatch.ex:1042`
  * `worker/dispatch.ex:1074`
  * `worker/dispatch.ex:2155`
  * `worker/review_gate.ex:4226`

  `ByBudget` therefore never degrades (`agents/routing/by_budget.ex`, moduledoc: "only *useful* once the ledger is queried into a snapshot on every dispatch"). A cost-aware policy has no data.
* **(Resolved by seams #7, bd-4jeqhg: `Dispatch` now decides once and threads `:routing_choice`; policies get `%{cost_usd_today: float}` from `Routing.ledger_snapshot/1`.) `choose/3` was called more than once per dispatch.** Once to pick the quota-gate provider (`dispatch.ex:1074`) and again to build the spawn (`dispatch.ex:2155`), and the calls are not guaranteed to run in the same process. `RoundRobin` keeps its cursor in the process dictionary (`agents/routing/round_robin.ex:48-54`). Any stateful or learning policy can therefore gate on one provider and spawn on another. Either the contract must say "pure and idempotent", or core must call it once and thread the choice.
* **Missing inputs:** repo (acknowledged at `loop/canary.ex:64`), role (author, reviewer or implementer), provider availability, and quota headroom.
* **Missing output:** it cannot choose a **provider account or credential**. That is the lever cost-aware routing most wants, now that accounts exist (`accounts/provider_account.ex`).
* **Closed registration:** `@policies` and `@valid_policies` (`agents/routing.ex:34-41`).

### 2.6 `Archeto.Quota.Gate`: 1 callback

* `check(task, quota, workspace, opts) :: :allow | {:hold, term()} | {:overage, float()}`

**Verdict: wrong shape.**

* **The board bypasses the gate.** The callback is consulted at dispatch (`worker/dispatch.ex:1095-1108`) and on queue drain (`workflows/dispatch_queue.ex:391-406`). But the board's promotion gate, `Board.Snapshot.quota_hold/1` (`board/snapshot.ex:504-540`), never calls `check/4`. It calls `Gate` helpers directly. And `Quota.continue_mode?/1` is a module-identity test against `Gate.Continue` (`quota.ex:149-151`).

  With a Pro gate installed, Autopilot and the board keep applying *core's* hold logic. The board paints holds the dispatcher would not honour, or promotes cards the dispatcher then holds. The gate needs a second callback, the board-level question: "is this workspace/provider/account held, and why?"
* **Wrong input for budgets.** The input is a provider *utilization* snapshot. There is no spend or budget input, so a dollar-denominated gate must query the ledger itself.
* **Wrong output for routing.** It cannot express "allow, but route cheaper". There is no `{:downgrade, choice}` decision, so quota and routing cannot cooperate.
* **Wrong resolution.** `Quota.gate_for_workspace/1` checks the global `:archeto, :quota, :gate` override *first* (`quota.ex:126`). Per workspace, the only selector is the two-value `quota.on_exhaustion` enum. A Pro gate can therefore only be installed install-wide, for every workspace at once.

---

## 3. `Archeto.Quota.Gate` vs `Archeto.Workflows.QuotaGate`

**They were layered, not duplicate, and the question is now moot because `Workflows.QuotaGate` no longer exists.**

* **`Workflows.QuotaGate`** (last seen at `a05a2403^:apps/archeto/lib/archeto/workflows/quota_gate.ex`):
  * Declared `quota_headroom(provider_account_id, opts) :: non_neg_integer() | :unlimited`.
  * It was the **Conductor's per-graph concurrency clamp**, folded into `effective_cap = min(workspace_max, system_max, quota_headroom)`.
  * Its `Default` implementation deferred the over-cap decision to `Archeto.Quota.Gate.over_cap?/2`, so it was a *consumer* of `Quota.Gate`'s shared logic that answered a different question ("how many slots?") at a different point (Conductor drain, not per dispatch).
  * It was swapped globally through `config :archeto, :conductor_quota_gate`.
* **Removal:** it was deleted with the Conductor in `a05a2403` ("Remove workflow Graphs and the Conductor — the board scheduler is the only dispatcher", #1965, 2026-09-22). The commit says so explicitly: "`Workflows.QuotaGate` / `QuotaGate.Default` (Conductor-only; Autopilot reads `Quota.Gate` / `Board.Snapshot.quota_hold/1`)".
* **Surviving references are stale or negative:**
  * `apps/archeto/test/archeto/workflows/graph_removal_test.exs:16-17` asserts the module is *not* compiled.
  * `docs/provider-account-design.md:313,438,784` still describes it as live.
* **The policy seam is `Archeto.Quota.Gate`,** with the shape defects in §2.6.

The "how many concurrent slots" question now has **no seam at all**. The board scheduler's slot gate used to read `Settings.conductor_system_max_concurrent` and workspace `conductor.max_concurrent` directly; DC1 (bd-74mtmp) deleted both, and the slot count is now the sum of the machines' caps (`Archeto.Nodes.Capacity`) under the provider accounts' ceilings. See §6, cross-workspace policy.

---

## 4. The `Application.get_env/3` module-swap idiom vs multi-workspace

### 4.1 Existing call sites

| Key | Default | Site | Kind |
|---|---|---|---|
| `:review_gate_fix_round_dispatcher` | self | `workflows/review_gate_fix_round_dispatcher.ex:135` | test seam (internal) |
| `:merge_queue_conflict_resolver` | `MergeQueue.ConflictResolver` | `workflows/merge_queue.ex:397-401` | test seam (internal) |
| `:merge_queue_revise_dispatcher` | `MergeQueue.ReviseDispatcher` | `workflows/merge_queue.ex:407-411` | test seam (internal) |
| `:dispatch_queue_dispatcher` | `Worker.Dispatch` | `workflows/dispatch_queue.ex:283` | test seam |
| `:migrations_module` | `Archeto.Migrations` | `worker/dispatch.ex:901` | test seam |
| `:sessions_runner` | `Sessions.Runner.Host` | `sessions.ex:606-607` | test seam (internal) |
| `:sessions_terminal` | `Sessions.Terminal.Tmux` | `sessions.ex:619-621` | test seam (uncertain; §1 row 11) |
| `:quota` → `:gate` | nil, then `Throttle`/`Continue` by workspace | `quota.ex:126` | **the only policy seam using it**; kill switch plus test injection |
| `:github_limiter_server` | self | `github/limiter.ex:285` | swaps a *registered process name*, not a behaviour module |

The description cites `worker/dispatch.ex:747`. At this baseline that line is inside `resolve_session_resume_provider/3` and holds no `get_env`. The only module swap left in `dispatch.ex` is `:migrations_module` at :901.

**Five of the six named seams do not use `get_env` at all.** Agents, trackers, mergers, routing policies and session providers resolve through closed compile-time maps, keyed by a value read from `workspace.config` or the persisted row.

### 4.2 Evaluation

* A global `get_env` swap is fine for what it is used for today: test injection and kill switches.
* It **cannot** express "workspace A uses the Pro routing policy, workspace B uses core". The only way to bend it that far is to put workspace ids into release config, which inverts ownership: workspaces are runtime data, and release config is deploy-time.
* Where it does touch a policy seam (`quota.ex:126`), it actively *defeats* per-workspace selection, because the global override wins.

### 4.3 Is per-workspace seam resolution required? **Yes.**

"An installation can run multiple workspaces side by side, each with its own repos, tracker, and merge settings". A paid capability that can only be switched on for the whole installation forces the operator to buy Pro for every workspace, or for none. It also makes a gradual rollout (one workspace first) impossible.

The good news is that **per-workspace *selection* already exists for four of the five genuine seams.** What is missing is **open *registration***, and registration does not need to be per workspace: the paid-tier bundle is installed per release, not per workspace (distribution is a private repo plus a licence-keyed compiled bundle, no Hex; see `licensing-model.md`, "The paid tier").

### 4.4 Mechanism (implemented, see §4.5): install-global registry, per-workspace selection

1. **`Archeto.Extension` behaviour** (new):

   ```elixir
   @callback contributions() :: [{seam :: atom(), key :: String.t(), module()}]
   @callback mcp_tools() :: [Archeto.MCP.Catalog.tool()]   # optional, see §5
   ```

   Here `seam` is one of `:agent`, `:tracker`, `:merger`, `:routing_policy`, `:quota_gate`, `:session_provider`, `:mcp_agent_config`, `:quota_snapshot`.
2. **Registration:** `config :archeto, :extensions, [ArchetoPro.Extension]`, read once at boot. This is the one legitimate install-global `get_env`.
3. **`Archeto.Extensions`** (new) loads the list in `Archeto.Application.start/2` before any consumer starts. It:
   * checks that each contributed module exports every non-optional callback of the seam's behaviour (`behaviour_info(:callbacks)`);
   * **fails boot** on a key that collides with a core key, so Pro can add but never shadow core, per `licensing-model.md` §5 ("The paid tier");
   * stores the merged maps in `:persistent_term`. A lookup is one term read, so the per-dispatch cost is negligible.
4. **Each dispatcher's registry becomes `core ∪ extensions`:** `Agents.adapters/0`, `Trackers.adapters/0`, `Mergers.adapters/0`, `Routing.policies/0`, `Sessions.Provider.adapter/1`, `MCP.AgentConfig`, and the quota-gate and snapshot lookups. The `valid_*` lists derive from the merged maps, so `ValidateConfig` accepts `tracker.type: "azure_devops"` exactly when a package that provides it is installed.
5. **Selection stays in `workspace.config`**, under keys that already exist: `agent.type`, `tracker.type`, `merge.strategy`, `routing.policy`. There is one new key, `quota.gate`: a registry key, with the existing `quota.on_exhaustion` kept as core shorthand. `ValidateConfig` already allows unknown top-level keys (`validate_config.ex:47`), so a Pro-specific config block needs no migration.
6. **Demote `:archeto, :quota, :gate`** to a test-and-kill-switch seam that can only force the core `Throttle`, never install a policy.
7. **Missing callbacks** added as optional, defaulting to today's behaviour:
   * `prepare(workspace, opts)` on `Agent`, `Tracker` and `Merger`
   * `splice_prompt/2` declared on `Agent`
   * a board-level hold callback on `Quota.Gate`
8. **Persisted atoms:** `Issue.tracker_type` (`tasks/issue.ex:713,725`) and `Session.provider` (`sessions/session.ex:380`) drop the compile-time `one_of` in favour of a runtime validation against the registry. A row whose provider package was later uninstalled degrades the way `Trackers.adapter_for_workspace_type/2` already does (warn, fall back to `None`, `trackers.ex:368-385`) instead of failing to load.

**Modules that would change:**

* **New:**
  * `extension.ex`
  * `extensions.ex`
* **Boot:**
  * `application.ex`
* **Registries:**
  * `agents.ex`
  * `agents/agent.ex`
  * `agents/routing.ex`
  * `trackers.ex`
  * `trackers/tracker.ex`
  * `mergers.ex`
  * `mergers/merger.ex`
  * `quota.ex`
  * `quota/gate.ex`
  * `quota/gate/snapshot.ex`
  * `sessions/provider.ex`
  * `mcp/agent_config.ex`
* **MCP catalog (§5):**
  * `mcp/catalog.ex`
  * `mcp/refine_policy.ex`
* **Persistence and validation:**
  * `tasks/issue.ex`
  * `sessions/session.ex`
  * `tasks/workspace.ex`
  * `tasks/workspace/changes/validate_config.ex`
* **Callers:**
  * `board/snapshot.ex`
  * `worker/dispatch.ex`
  * `worker/review_gate.ex`
  * `worker.ex`

### 4.5 Implementation status (bd-dyo17r)

Items 1–5 of §4.4 are implemented: `Archeto.Extension`, `Archeto.Extensions` (`:persistent_term`, loaded in `Archeto.Application.start/2`), and `Archeto.Extensions.Core`, through which core's own adapters register with the same validation as an external package. Differences from the proposal as written:

* **Keys are strings in `contributions/0`**, as proposed, and atoms in the registry (`Archeto.Extensions.registry/1`), because every dispatcher and persisted column already keys on atoms. The conversion happens once, at boot, from operator-controlled config.
* **Seams opened:** `:agent`, `:tracker`, `:merger`, `:routing_policy`, `:quota_gate`, `:session_provider`, `:mcp_agent_config`. `:quota_snapshot` is opened too, behind a new behaviour, `Archeto.Quota.Gate.Snapshot.Source` (`normalize/2`). A source is keyed by the quota struct's module name (`Atom.to_string(MyApp.FooQuota)`); `Snapshot.normalize/2` looks the row's `__struct__` up in the registry and returns `nil` (fail open) when none is registered. The Anthropic, Codex and Google projections moved out of `snapshot.ex` into `Snapshot.Anthropic` / `.Codex` / `.Google`, which `Extensions.Core` registers like any extension.
* **Collisions:** the rule is uniform. Any `{seam, key}` that is already registered fails boot, and core is simply loaded first.
* **`quota.gate`** (item 5) is read by `Quota.gate_for_workspace/1` and validated by `ValidateConfig` against the registered `:quota_gate` keys. It sits *below* the install-global `:archeto, :quota, :gate` override; demoting that override is §7 item 6 and is not done here.
* `Extension.mcp_tools/0` is collected by `Extensions.mcp_tools/0`, and `MCP.Catalog` has since started reading it (§7 item 8, **Exists**).
* `valid_agent_types/0`, `Routing.valid_policies/0`, `Workspace.valid_tracker_types/0` and `Workspace.valid_merger_strategies/0` now derive from the registry, in registration order (core first), so `ValidateConfig` accepts an extension's key exactly while it is installed.

Disposition of the §4.1 `Application.get_env/3` sites:

| Key | Disposition |
|---|---|
| `:quota` → `:gate` | Demoted (seams #6, bd-60115o): still read first, but only a core gate (`Throttle` / `Continue`) is honoured; any other value is ignored, so it can never install a policy. A workspace selects an *installed* gate through `quota.gate`. At `cd10bf2ab` `Quota.Gate` declares only `check/4`: no `board_hold` callback was found, so the board-level callback remains **Open** (§7 item 6). |
| `:review_gate_fix_round_dispatcher`, `:merge_queue_conflict_resolver`, `:merge_queue_revise_dispatcher`, `:dispatch_queue_dispatcher`, `:migrations_module` | Test-only seams over §1 "Internal" behaviours. Not extension points, deliberately left alone. |
| `:sessions_runner`, `:sessions_terminal` | Test-only (`Terminal` is "uncertain", §1 row 11; revisit only with a hosted tier). |
| `:github_limiter_server` | Swaps a registered process name, not a behaviour. |

Not done here, and still open for their own tickets: the hard-coded `case` seeding in `Agents.prepare/2`, `Trackers.prepare/2` and `Mergers.prepare/1` (§7 item 5, since partly addressed by `prepare/2` callbacks; an external adapter needing per-process config is not seeded), `Quota`'s `@provider_codes`, and the `arb workspace create` client-side `--tracker-type`/`--merger-strategy` allow-lists in `archeto_cli`, which cannot read the server's registry.

---

## 5. Can `Archeto.MCP.Catalog` accept tools from an external package? **No at the baseline; yes now (see "Status at `cd10bf2ab`")**

* **The tool list is fixed at compile time.** It is a compile-time literal, `@raw_tools [...]` (`mcp/catalog.ex:134`), post-processed into the module attribute `@tools` (`mcp/catalog.ex:2206`).
* **Every read goes through `@tools` and nothing else.** That covers:
  * `all/0` (:2218)
  * `visible/1` (:2230-2231)
  * `fetch/1` (:2235)
  * `call/3` (:2253)

  None consults application env, a registry or a runtime table.
* **Its consumers are fixed too.** The transport consumes only `Catalog.visible/1` and `Catalog.call/3` (`apps/archeto_web/lib/archeto_web/mcp/plug.ex:355,372`). The tier vocabulary is the closed `:worker | :coordinator | :refine` (`mcp/scope.ex:81,96`).

The *shape* is extension-friendly. A tool is a plain map with a `handler` function capture (`mcp/catalog.ex:95-101`), and `RefinePolicy` is an exhaustive allow-list that **denies** any tool it has not ruled on (`mcp/refine_policy.ex:54-195`). So an externally registered tool would be safely invisible to browser refine sessions by default.

The fix is small. Build `@tools ++ Extensions.mcp_tools()` at boot into `:persistent_term`, and have `all/0`, `visible/1` and `fetch/1` read that. Reject name collisions with core tools at boot. Until then, a Pro tier ships no MCP tools.

---

## 6. Candidate commercial capabilities → seam status

| Capability | Status | Detail |
|---|---|---|
| **Cost attribution & chargeback** | **Seam missing** (`Archeto.Usage`) | The ledger (`usage/event.ex`) attributes cost to task, workspace, repo, model, provider, provider account, credential, worker run and session. It has no team, cost-centre, tag or user dimension. `Usage.summarize/1` groups only by the closed `@valid_by` list (`usage.ex:104`). Pricing is hard-coded per provider (`usage/claude_pricing.ex:85-117`, `agents/gemini/pricing.ex:54`), and Codex cost is always nil (`agents/codex/stream.ex:55`). Rows are written with direct `Ash.create` calls from six places with no hook (e.g. `worker.ex:1686`, `sessions/usage_ingest.ex:443`). **Needed:** a `Usage.Attributor` behaviour (extra dimensions at write time), an open `group_by` registry, and a `Pricing` behaviour. The cheapest time to add the dimension column is before a customer's ledger is large. |
| **RBAC & SSO** | **Seam missing** (`ArchetoWeb.Router` / `Archeto.MCP.Scope`) | There is no user, role or membership resource. The `:browser` pipeline has no auth plug (`apps/archeto_web/lib/archeto_web/router.ex:44-51`). `ApiAuth` lets an unauthenticated loopback request through as `mcp_scope: nil` (`apps/archeto_web/lib/archeto_web/plugs/api_auth.ex:54-55`). No Ash resource declares `policies` or `authorizers`, and `actor:` is passed only as a PaperTrail label (`paper_trail.ex`). The only authorization concept is the three-tier MCP `Scope`. **Needed:** an authentication plug slot in both pipelines, an `Archeto.Actor` notion threaded as the Ash actor, and Ash policy stubs that core satisfies trivially (single operator) and Pro can tighten. This is the most expensive seam to retrofit, because every LiveView mount and Ash call site gains an actor. |
| **Cross-workspace policy enforcement** | **Seam missing** (`Archeto.Settings` / `ValidateConfig`) | Installation-wide settings (`settings.ex`, `installation_settings`) and per-workspace `config` compose through hard-coded precedence rules: quota `min(account, workspace)` (`quota/gate.ex`), security-policy floor (`agents/security_policy.ex:198-272`), and slot caps (`board/snapshot.ex:410`). No hook can veto or clamp a workspace's config against an org policy. **Needed:** a `Workspace.ConfigPolicy` behaviour invoked from `ValidateConfig.change/3` (`validate_config.ex:56`), plus a read-time clamp at the existing precedence resolvers. |
| **Compliance-grade audit & retention** | **Seam is wrong shape** (`Archeto.Events` / retention) | `Events.Record` exists and is broadcast on PubSub (`events.ex:124-142`), but it is mutable (`defaults [:read, :destroy]`, `events/record.ex:41`) and pruned at 7 days by default (`events/retention.ex`). `usage_events` is also destroyable (`usage/event.ex:91`) and has no retention policy at all. Retention is config values, not a policy seam. AshPaperTrail covers `Workspace`, `Issue`, `Skill`, `Dependency` and `PendingWrite` only. There are **no** `:telemetry.execute` calls in app code. **Needed:** an `Archeto.Audit.Sink` behaviour (or `:telemetry` events at the existing `Events.broadcast/3` choke point, which costs nothing if nobody attaches), and a `Retention.Policy` behaviour so a Pro tier can hold records for longer, export them, or seal them. |
| **Advanced model routing** | **Seam exists: `Archeto.Agents.Routing.Policy`, wrong shape** | See §2.5: it is never fed ledger data, it is called several times per dispatch, it cannot pick an account, and its registry is closed. |
| **Quota / budget policy** | **Seam exists: `Archeto.Quota.Gate`, wrong shape** | See §2.6: the board bypasses it, its input is utilization-only, it cannot downgrade, and a global override beats the workspace. The dollar-denominated pieces are advisory only: `Usage.Budget`/`BudgetPatrol` page and never block (`usage/budget_patrol.ex`), `quota.overage_alert_usd` only alerts, and `routing.budget_usd_per_day` is inert. |

---

## 7. Seam work, prioritized (status in the table at the top)

Statuses are in the table at the top. This list is ordered by **(cost to add later) − (cost to add now)**: the widest gap comes first. Sizes are D0–D4. They were written as proposals; that table records what was built.

1. **Open registration: `Archeto.Extension` plus `Archeto.Extensions` (§4.4 items 1–5).** **D3.** Every other Pro seam depends on it. Once a Pro package exists, it would have to monkey-patch closed maps, and changing the registry contract then breaks a shipped customer artifact.
2. **Actor threading and an auth plug slot (RBAC/SSO groundwork).** **D4.** This touches every Ash call site and LiveView mount. It grows linearly with the codebase every week, and retrofitting it under a paying customer's SSO integration is the single most expensive item on this list.
3. **Replace the persisted-atom `one_of` constraints with registry validation** (`tasks/issue.ex:713,725`, `sessions/session.ex:380`). **D2.** Constraint changes on persisted rows get more expensive with every stored row and every downstream consumer of the enum. It is cheap while only core types exist.
4. **Attribution dimensions on `usage_events` plus a `Usage.Attributor` write hook.** **D2.** Chargeback over history needs the dimension on rows written *now*. Every month without it is ledger that can never be attributed retroactively.
5. **Add `prepare(workspace, opts)` callbacks to `Agent`, `Tracker` and `Merger`, and delete the hard-coded `case` seeding** (`agents.ex:253-258`, `trackers.ex:82-131,404-409`, `mergers.ex:80-151`). **D2.** This is a mechanical refactor with three in-tree adapters each. It gets worse with every adapter added in the meantime (Linear and Shortcut already doubled the tracker count).
6. **`Quota.Gate` board-hold callback, and route `Board.Snapshot.quota_hold/1` through the resolved gate; demote the global `:gate` override** (§2.6). **D2.** The board/dispatcher divergence is latent today because there are only two in-tree gates. A third implementation exposes it immediately, and the fix is a callback addition that is breaking once external implementations exist.
7. **Single routing decision per dispatch, and a real ledger snapshot for `Routing.Policy.choose/3`** (§2.5). **D2.** Adding required inputs to a one-callback behaviour is a breaking change for every external implementation, so they should be added before any exist. The multiple-call inconsistency is already a latent bug for `RoundRobin`.
8. **Open `MCP.Catalog` to `Extension.mcp_tools/0`** (§5). **D1.** Small and self-contained, and adding it later is not much costlier. It ranks here only because it is the difference between a Pro tier that can and cannot ship coordinator tools.
9. **Audit sink and `:telemetry` events at `Events.broadcast/3`, plus a `Retention.Policy` behaviour.** **D2.** Emitting telemetry costs nothing until attached. Retention is later-cheap *except* that records pruned under the 7-day default before a customer arrives cannot be recovered.
10. **`Workspace.ConfigPolicy` hook in `ValidateConfig`** (cross-workspace policy). **D1.** There is one choke point (`validate_config.ex:56`), so it is cheap now and only moderately worse later.
11. **`Pricing` behaviour replacing the per-provider price tables.** **D1.** It is small and isolated. Later-cost stays low because prices are read at a few sites.
12. **Documentation fixes.**
    * **Done.** `docs/licensing-model.md` was rewritten as current state, and `docs/provider-account-design.md` already marks `Workflows.QuotaGate` as deleted.

    **D0.** This is cheap at any time. It is listed last only because it carries no later-cost penalty, but it should ride along with item 1.

**Explicitly not proposed:** promoting any of the eleven internal behaviours (§1) to seams. They exist for test injection or code reuse, and freezing them as a public contract would add cost with no commercial upside. `Sessions.Terminal` (uncertain) should be revisited only if a hosted or multi-host tier becomes a real candidate.
