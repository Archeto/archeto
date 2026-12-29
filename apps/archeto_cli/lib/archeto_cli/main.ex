defmodule ArchetoCli.Main do
  @moduledoc """
  Escript entry point. The CLI uses an `archeto <resource> <verb>` grammar (`ato` is
  its short alias, a symlink; `ward`, `wm` and `arb` are deprecation shims that exec
  `archeto`):
  the first token names a resource (or a flat meta command), the second the
  action on it.

  ## Resources

      archeto ticket list     [--state ...] [--type ...] [--priority ...] [--labels ...] [--tracker]
      archeto ticket show     <id>
      archeto ticket create   <title> [--description ...] [--priority ...] [--type ...]
                                   [--acceptance a | --acceptance-file PATH]
                                   [--notes t] [--qa-notes t] [--deployment-notes t]
                                   [--deps id1,id2] [--labels a,b] [--parent <parent-id>]
                                   [--auto-close] [--tracker-ref R] [--tracker-type T]
                                   [--tracker-context-type T] [--tracker-context-ref R]
                                   [--require-provider p | --exclude-provider p]
                                   [--depends-on id1,id2] [--blocks id1,id2]
      archeto ticket create   --from-file <batch.json|batch.yaml|-> [--promote] [--force]   (atomic graph)
      archeto ticket update   <id> [--title ...] [--priority N] [--difficulty N] [--type T]
                                   [--description d] [--notes t | --append-notes t]
                                   [--acceptance a | --acceptance-file PATH]
                                   [--qa-notes text] [--deployment-notes text]
                                   [--pr-body text] [--pr-ref R] [--target-branch B]
                                   [--tracker-ref R] [--tracker-type T]
                                   [--tracker-context-type T] [--tracker-context-ref R]
                                   [--auto-close | --no-auto-close]
                                   [--require-provider p | --exclude-provider p |
                                    --clear-provider-constraint]
                                   [--permission p] [--remove-permission p]
                                   ("" clears a field; `archeto ticket update --help` lists all)
      archeto ticket close    <id> [--reason ...] [--no-upstream]
      archeto ticket reopen   <id>
      archeto attention       [--owner coordinator|operator] [--workspace <id|name>]
                                   the open attention queue (tickets needing someone)
      archeto verify          <id> --observed "<evidence>" | --failed "<evidence>"   (== archeto ticket verify)
      archeto ticket permit   <id> <permission> [--deny] [--reason "<why>"]
                                   grant or deny a permission a worker asked for (operator-only
                                   bindings need operator proof; a network: grant is live)
      archeto ticket verify   <id> --observed "<evidence>" | --failed "<evidence>"
                                   record the post-merge restart-and-observe result
                                   for a ticket in state verifying
      archeto ticket resolve  <id> --accept-as-is|--amend|--send-back|--reject "<reasoning>"
                                   [--gate review_gate|notes_gate|commit_gate] [--round N]
                                   [--fix-round-attempt N]
                                   record your answer to a gate escalation — what the
                                   coordinator decided and why (bd-4qjl0q)
      archeto ticket claim    <ref> [--force] [--repo <repo>]
      archeto ticket sync     [--dry]
      archeto ticket ready
      archeto ticket dispatch <id> [<repo>] [--provider claude|gemini|codex|grok | --no-agent]
                           [--model <name>] [--force] [--over-cap]
                           [--force-quota [--force-quota-reason <why>]]
                                   (== archeto dispatch; --with-claude/--with-gemini are deprecated aliases)

                                   `archeto issue …` is a deprecated alias for `archeto ticket …`:
                                   it still runs, and prints a one-line note on stderr.

      archeto epic floor      <id> P1|P2|P3|none
                                   set or clear an epic's priority floor: its children
                                   are scheduled as min(own priority, floor). Operator
                                   and coordinator only; P0 is never a floor.

      archeto worker list
      archeto worker show     <task-id>
      archeto worker runs     [<task-id>] [--kind K] [--state S] [--outcome O] [--before ISO] [--limit N]
      archeto worker runs     --run <run-id> | <task-id> --corpus
      archeto worker log      <task-id> [--run <run-id>] [--tail N]
      archeto worker prompt   <task-id> [--run <run-id>]
      archeto worker stop     <task-id>
      archeto worker resume   <task-id> [<repo> | --repo <repo>] [--model <name>] [--force]
                           [--force-quota [--force-quota-reason <why>]] [--mode session|briefing]
      archeto worker review   <task-id> [--repo <repo>] [--model <name>] [--force] [--automation <mode>]
                           [--force-quota [--force-quota-reason <why>]]
      archeto queue retry-auto-resolve <task-id>
      archeto queue restart-watchdog   <task-id>
      archeto queue rerun-ci           <task-id> [--mode <mode>] [--workflow <w>] [--input k=v]
      archeto queue mark-ci-external   <task-id> <note...>
      archeto review          <task-id> | --pr <url|number> [--report-only] [--force] [--follow-up|--no-follow-up]
                           [--scope diff|repo] [--automation <mode>] [--repo <repo>]
                           [--tracker-context-ref <ref> [--tracker-context-type <t>]]
      archeto review list     [--status running|completed|failed] [--since <ts>] [--limit <n>]
      archeto review show     <record-id>              proposed comments, numbered
      archeto review transcript <record-id> [--tail <n>] [--no-prompt]
      archeto review rounds   <task-id> [--limit <n>]  ReviewGate rounds + outcome
      archeto review greenlight <record-id> [--select all|none|0,2] [--no-post-verdict]
      archeto review resolve  <task-id> --amend "<reasoning>"   (== archeto ticket resolve)

      archeto repo list
      archeto repo show       <name>

      archeto tracker migrate-epics [--apply | --rollback <manifest>] [--ref R] [--old-story archive|close]
                           [--manifest PATH] [--plan-out PATH] [--workspace <id|name>] [--dry-run] [--json]

      archeto skill list
      archeto skill show      <id|name>
      archeto skill create    <name> [--body ... | --body-file PATH | -] [--metadata JSON]
      archeto skill update    <id|name> [--name NEW] [--body ... | --body-file PATH | -]
                                   [--metadata JSON]
      archeto skill delete    <id|name> [--force]

      archeto account list                              [--provider p] [--include-merged] [--include-deleted]
      archeto account show    <ref>                      (uuid, provider:slug, or bare slug)
      archeto account create  <provider> <slug>          [--label ...] [--plan ...] [--max-concurrent N]
                           [--disable] [--provider-account-ref ID] [--provider-org-ref ID] [quota flags]
      archeto account set     <ref>                      [--label ...] [--plan ...] [--enable|--disable]
                           [--max-concurrent N|none] [--budget-split queue|fair] [--threshold-mode flat|paced]
                           [--throttle-threshold F]
                           [--weekly-threshold F] [--paced-floor F] [--weekly-paced-floor F]
                           [--pace-curve plateau|ramp] [--daily-burn-cap F|none] [--daily-burn-cap-mode shadow|enforce] [--weekly-warning-policy ignore|hold] [--window-seconds LABEL=SECONDS]
                           [--pace-exempt-priority 0..4|none] [--pace-exempt-threshold F]
                           [--weekly-pace-exempt-threshold F] [--unset QUOTA_KEY]
      archeto account attach  <workspace> <provider> <ref> [--share N] [--weight N]
      archeto account detach  <workspace> <ref>
      archeto account rotate  <ref> --kind k --env-var V (--secret S | --secret-file PATH | -)
      archeto account merge   <from-ref> --into <into-ref>

      archeto dep add         <from> <type> <to>
      archeto dep add         --stdin   (JSON edges or `<from> <type> <to>` lines; per-edge results)
      archeto dep remove      <from> <to>

      archeto config get      [dotted.key] [--workspace W] [--json]
      archeto config set      <dotted.key> <value> [--workspace W] [--force]
      archeto config unset    <dotted.key> [--workspace W] [--force]

      archeto server start    [--timeout SECONDS] [--json]
      archeto server restart  [--timeout SECONDS] [--json]
      archeto server deploy   [--version vX.Y.Z] [--timeout SECONDS] [--json] [--force] [--allow-active-workers]
                           deploy from a GitHub Release (add --git-pull for the
                           legacy git-pull deploy).
      archeto server migrate  [--json]
      archeto server doctor   [--json]
      archeto server version  [--json]

      archeto batch           [--file PATH] [--continue-on-error]
                                   run many archeto commands in ONE VM: one command per line from
                                   stdin or --file, one JSON result per line. The CLI analogue
                                   of the bulk API/MCP verbs; use it instead of shell loops.

      archeto dashboard login [--json]   print a one-time browser login link

      archeto workspace list
      archeto workspace show  <id>

      archeto message inbox   [--all | read <id> | clear | <task-id>]
      archeto message send    <recipient> <body> [--subject ...] [--task bd-x] [--kind ...]
                                   (--directive is a deprecated alias for --task)
      archeto message notify  [--limit N]

      archeto usage show      [--by day|task|epic|workspace|repo|model|step|provider]
                                   [--since 7d|24h|<iso>] [--workspace <id>] [--limit N]
      archeto usage events    [--task <task-id>] [--workspace <id>] [--step work|review]
                                   [--since ...] [--limit N]

      archeto loop analyze    [--since 7d|24h|<iso>] [--until <iso>] [--limit N]
                                   [--workspace <id>] [--propose] [--discover] [--difficulty-feed] [--competence-feed] [--json]
      archeto loop pending    [--state proposed|hypothesis|...] [--kind ...]
                                   [--workspace <id>] [--limit N] [--json]
      archeto loop diff       <id>
      archeto loop apply      <id> | all [--state proposed]
      archeto loop reject     <id> [--reason "..."]

      archeto trust show      [<provider/model>] [--json]   tiers, records, recent events, proposals
      archeto trust promote   <provider/model> --to <tier> --reason "..."
                                   operator only: mints proof over the operator socket
      archeto trust confirm   <provider/model>              let an automatic suspension stand
      archeto trust dismiss   <provider/model> --reason "..."   a false positive: the tier returns

      archeto settings get    [key] [--json]          install-wide settings (not workspace config)
      archeto settings set    <key> <value>
      archeto settings unset  <key>
      archeto settings schema [--json]

      archeto scheduler pause|resume|status
      archeto scheduler wait  [--timeout SECS] [--interval SECS]
      archeto node add     [--name N] [--label k=v ...] [--max-workers N] [--ttl 15m] [--token-file PATH]
                        mint a join token: prints the one-liner for the new node and,
                        separately, the token (terminal or --token-file only)
      archeto node list|show <name|id>|events <name|id>
      archeto node set <name|id> [--name N] [--label k=v ...] [--max-workers N|none]
                    [--workspace ID ...] [--allow-unenforced-network | --no-allow-unenforced-network]

      archeto provider pause <provider|account-ref> [--reason TEXT] [--stop-running]
      archeto provider resume <provider|account-ref>
      archeto provider list

      archeto quota           [--workspace <id|name>] [--json]

      archeto preflip-gate    [--json]
                                   §6.3's coverage-shadow rollout gate: may
                                   `merge.coverage_enabled` be flipped?

      archeto memory pending  [--state pending|rejected] [--json]   shared-memory promotion queue (operator only)
      archeto memory diff     <id>
      archeto memory apply    <id> [--overwrite]
      archeto memory reject   <id> --reason "..."
      archeto memory quarantine
      archeto memory restore  <name> [--reanchor]
      archeto memory distill  <session-id> [--max-bytes N] [--from-turn N] [--max-candidates N]
                                   [--max-cost-usd X]

      archeto alert list      [--workspace <id|name>] [--kind <k>] [--json]
      archeto breaker list    [--workspace <id|name>] [--kind <k>] [--open] [--json]
      archeto breaker reset   <signature> | --all [--kind <k>] [--json]

      archeto preview start   <ticket> [--repo R] [--no-wait] [--timeout SECS]
                                   run the ticket's checkout as a live app on its own
                                   port (worker.repos.<repo>.preview); prints the URL
      archeto preview stop    <ticket> [--repo R]
      archeto preview list    [--workspace <id|name>] [--json]
      archeto preview show    <ticket> [--repo R] [--json]
      archeto preview logs    <ticket> [-f] [--lines N] [--repo R]

      archeto screenshots list|stats [--days N] [--repo R] [-w W] [--json]
                                   capture records, or per-repo captured/failed/skipped/delivered
      archeto screenshots check [<ticket>] [--json]
                                   check .arbiter/screenshots.json as the `arb done` gate will (exit 1 if red)

      archeto support bundle  [--out <file>]      redacted diagnostics archive (version, doctor, config, logs)

      archeto grok-token                          a grok worker's GROK_AUTH_PROVIDER_COMMAND:
                                   prints {"access_token","expires_in"} from the server

      archeto image list      [--json]            worker images (podman backend) + base digest pins
      archeto image build     <repo> [--workspace <id|name>] [--json]
                                   build <repo>'s image from its DEFAULT BRANCH
      archeto image refresh   [--json]            re-pin base images now, then prune
      archeto image prune     [--json]            drop stale image tags and old cached CLI versions

      archeto install cli     [--json]
      archeto install mcp     --migrate [--from <name>] [--to <name>] [--project-dir <dir>]... [--dry-run] [--json]
      archeto install service [--system] [--uninstall] [--json]

      archeto mcp token mint  --tier coordinator [--workspace <id>] [--ttl <seconds>] [--json]
      archeto mcp token verify <token> [--json]

      archeto session list                        works with the server stopped (§4.7):
                                                reads systemd + tmux directly, never HTTP
      archeto session attach <id> [--read-only]

      archeto pair <ticket> [--json]               pair on a ticket: a hands-on agent session in
                                   its worktree, worked with you; no worker starts on it meanwhile
      archeto pair done <ticket> [--json]          Done: commit gate, then PR (pair-authored),
                                   ReviewGate, CI and the merge queue; ends the session
      archeto pair end <ticket> [--json]           end it without Done; worktree and branch kept

  ## Meta commands (no resource)

      archeto prime                Mission briefing — run at the start of a session
      archeto where                Resolve the active workspace / paths
      archeto init [path] [--force]
      archeto self-update          [--version vX.Y.Z] [--json] [--force]
                                download and atomically replace ~/.local/bin/archeto
                                (plus the ato alias and the ward/wm/arb shims) from the latest
                                GitHub Release (or --version).
                                alias: archeto upgrade
      archeto version
      archeto help

  ## Global flags

      --json               Emit machine-readable JSON (default is human-readable text)
      -w, --workspace <n>  Target workspace by name or id; overrides WARDMAST_WORKSPACE
      -h, --help           Show usage
      --allow-fanout, --force
                           Override the refusal when too many `archeto` VMs already run

  ## Env

      WARDMAST_HOST       Phoenix base URL (default http://127.0.0.1:4848, or the port a
                          running desktop app chose; falls back to ARB_HOST)
      ARB_FANOUT_WARN / ARB_FANOUT_MAX
                          Fan-out guard thresholds (default 16 / 64 other running `archeto` VMs);
                          ARB_ALLOW_FANOUT=1 lifts the refusal
      WARDMAST_WORKSPACE  Workspace name or id (unset: "default", else the sole workspace; falls back to ARB_WORKSPACE); overridden by -w / --workspace
  """

  def main(argv) do
    # Start :req's transitive applications. The escript bundles them but does
    # not auto-start. Without this, Req.get crashes with :finch not started.
    {:ok, _} = Application.ensure_all_started(:req)
    warn_legacy_invocation()
    Archeto.Fips.enforce_from_env!()
    configure_req_fips!()

    {allow_fanout?, argv} = take_allow_fanout(argv)
    if argv != [], do: ArchetoCli.FanOut.enforce!(allow_fanout?)
    run(argv)
    # Backstop: install any `arb` shim a command staged because `arb` was the
    # running escript, so no `install_links/1` caller can forget to.
    _ = ArchetoCli.Cmd.SelfUpdate.flush_pending_shim()
    :ok
  end

  # `ward` and `wm` are deprecated (R3): the shims `self-update` installs print the
  # notice themselves, but an old escript still sitting under one of those names
  # (a pre-rename release, an `install cli` copy) is the new CLI too and says so
  # here. `arb` is never flagged: inside a worker it is the frozen contract.
  defp warn_legacy_invocation do
    script =
      try do
        to_string(:escript.script_name())
      catch
        _, _ -> nil
      end

    case legacy_invocation_notice(script) do
      nil ->
        :ok

      notice ->
        # A pre-R3 CLI's deploy installs only `ward`: put `archeto`/`ato` beside it.
        case ArchetoCli.Cmd.SelfUpdate.bootstrap_from_legacy(script) do
          {:error, _} ->
            IO.puts(:stderr, ArchetoCli.Cmd.SelfUpdate.missing_cli_notice(Path.basename(script)))

          _ ->
            IO.puts(:stderr, notice)
        end
    end
  end

  @doc false
  @spec legacy_invocation_notice(String.t() | nil) :: String.t() | nil
  def legacy_invocation_notice(script) when is_binary(script) do
    case Path.basename(script) do
      name when name in ["ward", "wm"] -> ArchetoCli.Cmd.SelfUpdate.deprecation_notice(name)
      _ -> nil
    end
  end

  def legacy_invocation_notice(_), do: nil

  # Note: `Req.new/2` merges options with `Keyword.merge/2`, so any call site
  # passing its own `plugins:` replaces this global list and skips FIPS TLS.
  @doc false
  def configure_req_fips! do
    existing = Req.default_options()
    plugins = Keyword.get(existing, :plugins, [])

    unless ArchetoCli.FipsReqPlugin in plugins do
      Req.default_options(Keyword.put(existing, :plugins, plugins ++ [ArchetoCli.FipsReqPlugin]))
    end

    :ok
  end

  # `--allow-fanout` is stripped everywhere. `--force` also lifts the refusal; it is
  # stripped only when leading (`arb --force ticket show ...`) so subcommands with
  # their own `--force` (e.g. `ticket claim --force`) still receive it.
  defp take_allow_fanout(argv) do
    {leading, rest} = Enum.split_while(argv, &String.starts_with?(&1, "-"))
    {forced, leading} = Enum.split_with(leading, &(&1 == "--force"))
    argv = leading ++ rest
    allow? = forced != [] or "--allow-fanout" in argv or "--force" in argv

    {allow?, Enum.reject(argv, &(&1 == "--allow-fanout"))}
  end

  @doc """
  Run one `arb` command line (without the fan-out guard). `arb batch` calls this
  for each line so the whole batch is one VM and one guard check.
  """
  def run(argv) do
    # Strip -w / --workspace from the full argv before splitting into cmd/rest,
    # so the flag works at any position (including before the subcommand).
    {flag, workspace, argv} = extract_workspace_flag(argv)

    case argv do
      [] ->
        reject_flag!(flag, "archeto")
        usage_and_exit(0)

      ["help" | rest] ->
        reject_flag!(flag, "archeto help")
        help(rest)

      [h] when h in ["-h", "--help"] ->
        reject_flag!(flag, "archeto help")
        usage_and_exit(0)

      [v] when v in ["-v", "--version"] ->
        reject_flag!(flag, "archeto version")
        IO.puts("archeto #{ArchetoCli.Version.app_version()}")

      [cmd | rest] ->
        dispatch(cmd, rest, flag, workspace)
    end
  end

  # `arb node set --workspace W` (repeatable, or `none`) is the node's own pin
  # switch, not the global workspace selector: leave it for node.ex to parse.
  # Only the long form is the pin; `-w` stays global everywhere.
  defp extract_workspace_flag(["node", "set" | _] = argv) do
    {flag, name, rest} =
      ArchetoCli.Workspace.extract_flag(Enum.map(argv, &protect_pin/1))

    {flag, name, Enum.map(rest, &unprotect_pin/1)}
  end

  defp extract_workspace_flag(argv), do: ArchetoCli.Workspace.extract_flag(argv)

  defp protect_pin("--workspace"), do: {:pin, "--workspace"}
  defp protect_pin("--workspace=" <> _ = a), do: {:pin, a}
  defp protect_pin(a), do: a
  defp unprotect_pin({:pin, a}), do: a
  defp unprotect_pin(a), do: a

  # `-w` means nothing to help/version/the bare usage screen: refuse it rather
  # than run the command and ignore it.
  defp reject_flag!(nil, _verb), do: :ok

  defp reject_flag!(flag, verb),
    do: ArchetoCli.Output.die("unknown option #{flag_label(flag)} for #{verb}")

  defp dispatch(cmd, args, flag, ws_val) do
    # A `--workspace <name|id>` / `-w` flag anywhere in the invocation overrides
    # the active workspace, exactly as `ARB_WORKSPACE` does. Strip it centrally —
    # before any subcommand's own `OptionParser` runs — and seed the env so every
    # subcommand honors it uniformly, without each declaring the switch.
    {extra_flag, extra_name, args} = extract_workspace_flag([cmd | args])
    args = tl(args)
    flag = flag || extra_flag
    ws_val = ws_val || extra_name

    dispatch_resolved(cmd, args, flag, ws_val)
  end

  defp dispatch_resolved(cmd, args, flag, ws_val) do
    case ArchetoCli.AliasResolver.resolve(cmd) do
      {:ok, canonical} ->
        dispatch_known(canonical, args, flag, ws_val)

      {:unknown, suggestions} ->
        dispatch_legacy_or_unknown(cmd, args, suggestions, flag, ws_val)
    end
  end

  # An old flat command? Run its new form and point the user at it.
  defp dispatch_legacy_or_unknown(cmd, args, suggestions, flag, ws_val) do
    case legacy_redirect(cmd, args) do
      {:ok, canonical, new_args, new_form} ->
        case ArchetoCli.Verbs.fetch(cmd) do
          {:ok, entry} -> check_workspace_guard!(entry, flag, ws_val)
          _ -> :ok
        end

        IO.puts(
          :stderr,
          "archeto: note: `archeto #{cmd}` is now `archeto #{new_form}` — running it for you."
        )

        dispatch_known(canonical, new_args, flag, ws_val)

      :none ->
        IO.puts(:stderr, "archeto: unknown command: #{cmd}")

        if suggestions != [] do
          IO.puts(:stderr, "Did you mean: #{Enum.join(suggestions, ", ")}?")
        end

        IO.puts(:stderr, "Run `archeto help` for usage.")
        ArchetoCli.Output.halt(2)
    end
  end

  # `arb update` was dual-mode: an id edits a ticket, a bare/flag-first call
  # deploys. Split it across the two new homes.
  defp legacy_redirect("update", args) do
    if deploy_invocation?(args) do
      {:ok, "server", ["deploy" | args], "server deploy"}
    else
      {:ok, "ticket", ["update" | args], "ticket update"}
    end
  end

  defp legacy_redirect(cmd, args) do
    case ArchetoCli.Verbs.fetch(cmd) do
      {:ok, %{kind: :legacy} = entry} ->
        {:ok, entry.redirect_to, entry.prefix ++ args, ArchetoCli.Verbs.new_form(entry)}

      _ ->
        :none
    end
  end

  # A bare verb, or one whose first token is a flag, is a deploy. The moment a
  # positional appears (the ticket id) it's an edit.
  defp deploy_invocation?([]), do: true
  defp deploy_invocation?([first | _]), do: String.starts_with?(first, "-")

  # bd-4jojpw: `issue` was renamed `ticket`. The old resource name keeps working
  # for one release, with a single note on stderr so `--json` stdout stays clean.
  defp dispatch_known("issue", args, flag, ws_val) do
    {:ok, entry} = ArchetoCli.Verbs.fetch("issue")
    check_workspace_guard!(entry, flag, ws_val)
    ArchetoCli.Workspace.put_selected(ws_val)

    IO.puts(
      :stderr,
      "archeto: note: `archeto issue` is deprecated; use `archeto ticket` (same subcommands)."
    )

    run_entry(entry, args)
  end

  defp dispatch_known(name, args, flag, ws_val) do
    {:ok, entry} = ArchetoCli.Verbs.fetch(name)
    check_workspace_guard!(entry, flag, ws_val)
    ArchetoCli.Workspace.put_selected(ws_val)
    run_entry(entry, args)
  end

  defp check_workspace_guard!(entry, flag, ws_val) do
    cond do
      flag != nil and entry.workspace == :none ->
        ArchetoCli.Output.die("unknown option #{flag_label(flag)} for archeto #{entry.name}")

      flag != nil and is_nil(ws_val) ->
        ArchetoCli.Output.die(
          "option #{flag_label(flag)} for archeto #{entry.name} requires a value"
        )

      true ->
        :ok
    end
  end

  defp flag_label(flag) when is_binary(flag) do
    cond do
      String.starts_with?(flag, "--workspace=") -> "--workspace"
      String.starts_with?(flag, "-w=") -> "-w"
      true -> flag
    end
  end

  defp flag_label(_), do: "--workspace"

  defp run_entry(entry, args) do
    case entry.handler do
      __MODULE__ -> usage_and_exit(0)
      handler -> handler.run(ArchetoCli.Verbs.handler_args(entry, args))
    end
  end

  # Terminates the VM via `Output.halt/1` on every clause — spelled out so
  # dialyzer does not report it as an accidental "no local return".
  @spec help(term()) :: no_return()
  defp help(_), do: usage_and_exit(0)

  # Terminates the VM via `Output.halt/1` on every clause — spelled out so
  # dialyzer does not report it as an accidental "no local return".
  @spec usage_and_exit(non_neg_integer()) :: no_return()
  defp usage_and_exit(code) do
    IO.puts(@moduledoc)
    ArchetoCli.Output.halt(code)
  end
end
