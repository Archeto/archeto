defmodule ArchetoCli.Cmd.Issue do
  @moduledoc """
  `archeto ticket <verb>` — the ticket resource. `archeto issue <verb>` is a
  deprecated alias: it runs the same verb and prints a one-line note on stderr.

      archeto ticket list     [--state ...] [--type ...] [--priority ...]
                           [--labels ...] [--tracker]
      archeto ticket show     <id>
      archeto ticket create   <title> [--description ...] [--priority ...]
                           [--type ...] [--deps id1,id2] [--labels a,b]
                           [--parent <parent-id>] [--auto-close]
                           [--repo <repo_paths key>]
                           [--acceptance a | --acceptance-file PATH]
                           [--notes t] [--qa-notes t] [--deployment-notes t]
                           [--tracker-ref R] [--tracker-type T]
                           [--tracker-context-type T] [--tracker-context-ref R]
      archeto ticket create   --from-file <batch.json|batch.yaml|-> [--promote] [--force]
                           (a whole ticket graph, atomically; refs, depends_on, blocks)
      archeto ticket update   <id> [--title ...] [--priority N] [--difficulty N] [--type T]
                           [--description d] [--notes t | --append-notes t]
                           [--acceptance a | --acceptance-file PATH]
                           [--qa-notes text] [--deployment-notes text]
                           [--pr-body text] [--pr-ref R] [--target-branch B]
                           [--tracker-ref R] [--tracker-type T]
                           [--tracker-context-type T] [--tracker-context-ref R]
                           [--auto-close | --no-auto-close]
                           ("" clears a field)
      archeto ticket close    <id> [--reason ...] [--no-upstream]
      archeto ticket reopen   <id>
      archeto ticket promote  <id> [<id> ...] [--stdin] [--waive REASON]
      archeto ticket demote   <id> [<id> ...] [--stdin]
      archeto ticket rank     <id> [<id> ...] [--stdin] --top | --bottom | --before <id> | --after <id> [--pin | --unpin]
      archeto ticket rank     <id> --pin | --unpin
      archeto ticket verify   <id> --observed "<evidence>" | --failed "<evidence>"
      archeto ticket resolve  <id> --accept-as-is|--amend|--send-back|--reject "<why>"
                           [--gate g] [--round N] [--fix-round-attempt N]
                           (alias: archeto review resolve — bd-4qjl0q)
      archeto ticket permit   <id> <permission> [--deny] [--reason "<why>"]
      archeto ticket handoff  <id> --note "<what the operator has to do>"
      archeto ticket handback <id> [--note "<what changed>"]
      archeto ticket story-updated <epic> --child <id> ... | --all [--note "<text>"]
                           (the story folder now reflects these landed children)
      archeto ticket claim    <issue#> [--force] [--repo <repo>]
      archeto ticket claim    (--epic <id> | --query <q>) [--yes] [--force] [--repo <repo>]
      archeto ticket sync     [--dry]
      archeto ticket sync-upstream-close <id>
      archeto ticket ready
      archeto ticket attach   <id> <file-or-folder>... [--path-prefix <dir>] [--caption t]
                           (any file type; a folder keeps its relative paths)
      archeto ticket attachments <id>
      archeto ticket attachment-get <id> <attachment-id> [--out <file>]
      archeto ticket dispatch <id> [<repo>] [--provider claude|gemini|codex|grok | --no-agent]
                           [--model <name>] [--force] [--over-cap]
                           [--force-quota [--force-quota-reason <why>]]
  """

  alias ArchetoCli.Cmd
  alias ArchetoCli.Output
  alias ArchetoCli.Workspace

  # Pre-existing complexity 18 — baselined when bd-4x2yhq first
  # wired Credo up. Thresholds stay at the tool's own default so new
  # code is held to it; see the note in .credo.exs.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def run(argv) do
    # A `--workspace <name>` flag anywhere in an `arb ticket *` invocation
    # overrides the active workspace, exactly as `ARB_WORKSPACE` does. We
    # strip it here and seed the env so every subcommand below — each of
    # which resolves the workspace through `ARB_WORKSPACE` — honors it
    # uniformly, without each having to declare the switch itself.
    argv =
      case Workspace.take_flag(argv) do
        {nil, rest} ->
          rest

        {name, rest} ->
          System.put_env("WARDMAST_WORKSPACE", name)
          System.put_env("ARB_WORKSPACE", name)
          rest
      end

    case argv do
      ["list" | rest] -> Cmd.List.run(rest)
      ["show" | rest] -> Cmd.Show.run(rest)
      ["create" | rest] -> Cmd.Create.run(rest)
      ["update" | rest] -> Cmd.Update.edit_issue(rest)
      ["close" | rest] -> Cmd.Close.run(rest)
      ["reopen" | rest] -> Cmd.Reopen.run(rest)
      ["promote" | rest] -> Cmd.Promote.run(rest)
      ["demote" | rest] -> Cmd.Demote.run(rest)
      ["rank" | rest] -> Cmd.Rank.run(rest)
      ["verify" | rest] -> Cmd.Verify.run(rest)
      ["resolve" | rest] -> Cmd.Resolve.run(rest)
      ["permit" | rest] -> Cmd.Permit.run(rest)
      ["handoff" | rest] -> Cmd.Handoff.run(:operator, rest)
      ["handback" | rest] -> Cmd.Handoff.run(:coordinator, rest)
      ["story-updated" | rest] -> Cmd.StoryUpdated.run(rest)
      ["claim" | rest] -> Cmd.Claim.run(rest)
      ["sync" | rest] -> Cmd.Sync.run(rest)
      ["sync-upstream-close" | rest] -> Cmd.SyncUpstreamClose.run(rest)
      ["ready" | rest] -> Cmd.Ready.run(rest)
      ["dispatch" | rest] -> Cmd.Dispatch.run(rest)
      ["attach" | rest] -> Cmd.Attach.run(rest)
      ["attachments" | rest] -> Cmd.Attach.run_list(rest)
      ["attachment-get" | rest] -> Cmd.Attach.run_get(rest)
      ["--help" | _] -> IO.puts(@moduledoc)
      ["-h" | _] -> IO.puts(@moduledoc)
      [] -> Output.die("ticket requires a subcommand", usage_hint())
      [unknown | _] -> Output.die("unknown ticket subcommand: #{unknown}", usage_hint())
    end
  end

  @subcommands ~w(list show create update close reopen promote demote rank verify resolve permit handoff handback story-updated claim sync sync-upstream-close ready dispatch attach attachments attachment-get)

  @doc "Every verb `arb ticket` (and its deprecated alias `arb issue`) accepts."
  @spec subcommands() :: [String.t()]
  def subcommands, do: @subcommands

  defp usage_hint, do: "verbs: " <> Enum.join(@subcommands, ", ")
end
