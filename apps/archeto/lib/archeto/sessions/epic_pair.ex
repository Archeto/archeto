defmodule Archeto.Sessions.EpicPair do
  @moduledoc """
  A pair session on an epic with a `story_context` (bd-3u5jb2,
  `docs/design/story-planning-support.md` §6). `Archeto.Sessions.Pair` is the
  door: `open/2`, `finish/2` and `close/2` there send an epic here.

  The session works on the epic's own branch, cut from the story branch, with
  the code repos mounted read-only beside it. It holds an `:epic_pair` token
  and no push credential. **Done** is run by the server, which pushes the
  session's commits to the story branch (§6.4), without ReviewGate and without
  a PR. That is why the branch must be known to be unprotected and every commit
  must stay inside the story folder.

  What the session is drawn around is recorded on its row (`pair_context`) when
  it opens: the branch, the folder, the URL Done pushes to, the mounts and the
  story update rows that were open. Done reads that, not the worktree's config.
  """

  require Ash.Query
  require Logger

  alias Archeto.Mergers
  alias Archeto.Sessions
  alias Archeto.Sessions.Pair
  alias Archeto.Sessions.PodMode
  alias Archeto.Sessions.PromotionGrants
  alias Archeto.Sessions.Refine
  alias Archeto.Sessions.Session
  alias Archeto.Tasks.Dependencies
  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.IssueRepo
  alias Archeto.Tasks.ReferenceRepos
  alias Archeto.Tasks.StoryContext
  alias Archeto.Tasks.StoryContextUpdates
  alias Archeto.Tasks.Workspace
  alias Archeto.Worker.BranchNamer
  alias Archeto.Worker.BranchProtection
  alias Archeto.Worker.Dispatch
  alias Archeto.Worker.GitCredential
  alias Archeto.Worker.HostCredential
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Worker.StoryBranchGit, as: Git
  alias Archeto.Worker.Worktree
  alias Archeto.Workers.Run

  @run_role "epic_pair"
  @scope_prefix "epic-pair-"

  @doc "Whether `session` is an epic pair session."
  @spec epic?(Session.t()) :: boolean()
  def epic?(%Session{kind: :pair, pair_context: %{"kind" => "epic"}}), do: true
  def epic?(%Session{}), do: false

  # ---- opening -------------------------------------------------------------

  @doc """
  Open the epic's pair session, or reopen the live one.

  Refuses, changing nothing: `:epic_missing_story_context`, `:no_repo`,
  `{:story_branch_missing, ref}`, `{:protected_branch, ref, why}`,
  `{:branch_protection_unknown, ref, why}`,
  `{:story_push_credential_missing, repo}`, `:refine_session_live` and
  `{:sessions_unsupported, message}` (pod mode).

  Options are those of `Archeto.Sessions.Pair.open/2`, and `:db_flavour` for
  tests.
  """
  @spec open(Issue.t(), keyword()) :: {:ok, Pair.opened()} | {:error, term()}
  def open(%Issue{} = epic, opts \\ []) do
    # One open per epic at a time: the reference mounts of an epic are built in
    # one place, which a second open would rebuild under the first.
    lock = {{__MODULE__, :open, epic.id}, self()}

    :global.trans(
      lock,
      fn ->
        case Pair.live_session(epic.id) do
          {:ok, session} -> {:ok, %{session: session, reopened?: true}}
          :none -> start(epic, opts)
        end
      end,
      [node()]
    )
  end

  defp start(%Issue{} = epic, opts) do
    workspace = workspace(epic.workspace_id)

    with :ok <- sessions_supported(opts),
         {:ok, story} <- story(epic),
         :ok <- no_refine_session(epic.id),
         {:ok, repo_path} <- repo_path(epic, story.repo),
         :ok <- not_merge_target(epic, story),
         :ok <- story_branch_exists(repo_path, story.ref),
         {:ok, url} <- push_url(repo_path, story.ref),
         {:ok, _credential} <- credential(workspace, story.repo, url),
         :ok <- unprotected(workspace, story.repo, story.ref, url),
         {:ok, worktree, branch} <- worktree(epic, repo_path, story.ref),
         {:ok, scope_key, mounts} <- build_mounts(epic, story) do
      context = %{
        "kind" => "epic",
        "repo" => story.repo,
        "ref" => story.ref,
        "path" => story.path,
        "branch" => branch,
        "repo_path" => repo_path,
        "url" => url,
        "mount_scope" => scope_key,
        "mounts" => ReferenceMounts.refs(mounts),
        "story_rows" => Enum.map(StoryContextUpdates.open_rows(epic), & &1.id)
      }

      instructions = %{
        kind: :epic,
        issue: epic,
        workspace: workspace,
        worktree: worktree,
        branch: branch,
        target_branch: story.ref,
        repo: story.repo,
        repo_path: repo_path,
        path: story.path,
        mounts: mounts
      }

      launch(epic, workspace, context, instructions, opts)
    end
  end

  defp launch(%Issue{} = epic, workspace, context, instructions, opts) do
    selection = Refine.agent_selection(workspace)

    launch_opts =
      opts
      |> Keyword.drop([
        :name,
        :kind,
        :issue_id,
        :workspace_id,
        :cwd,
        :can_dispatch,
        :provider,
        :pair,
        :pair_context,
        :refine,
        :repo,
        :model,
        :thinking,
        :thinking_argv,
        :db_flavour
      ])
      |> Keyword.merge(
        name: Pair.display_name(epic),
        kind: :pair,
        issue_id: epic.id,
        workspace_id: epic.workspace_id,
        cwd: instructions.worktree,
        can_dispatch: false,
        pair: instructions,
        pair_context: context,
        model: selection.model,
        thinking: Refine.thinking(),
        thinking_argv: selection.thinking_argv
      )

    case safe_launch(launch_opts) do
      {:ok, session} ->
        {:ok, %{session: session, reopened?: false}}

      {:error, reason} ->
        :ok = ReferenceMounts.remove(context["mount_scope"])
        {:error, reason}
    end
  end

  # An insert refused by a plain database index surfaces as a raise (see
  # `Archeto.Sessions.Pair`).
  defp safe_launch(launch_opts) do
    Sessions.launch(launch_opts)
  rescue
    error ->
      Logger.warning(
        "Sessions.EpicPair: launching the session for #{launch_opts[:issue_id]} raised: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, error}
  end

  defp sessions_supported(opts) do
    flavour = Keyword.get_lazy(opts, :db_flavour, &Archeto.DbFlavour.current/0)

    if PodMode.unsupported?(flavour),
      do: {:error, {:sessions_unsupported, PodMode.message(flavour)}},
      else: :ok
  end

  defp story(%Issue{} = epic) do
    case StoryContext.of_epic(epic) do
      nil -> {:error, :epic_missing_story_context}
      story -> {:ok, story}
    end
  end

  defp no_refine_session(issue_id) do
    case Refine.live_session(issue_id) do
      {:ok, _session} -> {:error, :refine_session_live}
      :none -> :ok
    end
  end

  defp repo_path(%Issue{} = epic, repo) do
    with path when is_binary(path) <- Dispatch.resolve_repo_path(epic, repo),
         true <- File.dir?(path) do
      {:ok, path}
    else
      _ -> {:error, :no_repo}
    end
  end

  # Refused without asking the forge (§6.3): the repo's default branch, the
  # branch the workspace merges it into, and the epic's own target.
  defp not_merge_target(%Issue{} = epic, %{repo: repo, ref: ref}) do
    target =
      case Dispatch.ticket_checkout(epic, repo: repo) do
        {:ok, %{target_branch: branch}} -> branch
        _ -> nil
      end

    if ref == target or ref in StoryContext.default_branches(epic.workspace_id, repo),
      do: {:error, {:protected_branch, ref, "it is a default or merge target branch of #{repo}"}},
      else: :ok
  end

  # The story branch is never created here, so a typo cannot start a new one.
  defp story_branch_exists(repo_path, ref) do
    case Worktree.fetch_origin_tips(repo_path, [ref]) do
      {:ok, _} ->
        :ok

      {:error, {:fetch_failed, message}} ->
        if message =~ "couldn't find remote ref",
          do: {:error, {:story_branch_missing, ref}},
          else: {:error, {:story_fetch_failed, ref, message}}
    end
  end

  defp push_url(repo_path, ref) do
    case Git.push_url(repo_path) do
      {:ok, url} -> {:ok, url}
      :none -> {:error, {:branch_protection_unknown, ref, "the repo has no origin remote"}}
    end
  end

  # The credential Done pushes with: the repo's scoped one, or the operator's
  # (`nil`) only where the repo says `legacy_operator: true`. An unconfigured
  # repo is refused, although `HostCredential.for_repo/3` would answer `nil`
  # for it too (§6.4).
  defp credential(workspace, repo, url) do
    case GitCredential.plan(workspace, repo) do
      {:ok, %GitCredential{mode: :scoped}} -> scoped_credential(workspace, repo, url)
      {:ok, %GitCredential{mode: :legacy}} -> {:ok, nil}
      _ -> {:error, {:story_push_credential_missing, repo}}
    end
  end

  defp scoped_credential(workspace, repo, url) do
    remote =
      case BranchProtection.parse_remote(url) do
        {:ok, %{path: path}} -> [remote: path]
        {:unknown, _} -> []
      end

    req =
      case Application.get_env(:archeto, :host_credential_req_options, []) do
        [] -> []
        options -> [req_options: options]
      end

    case HostCredential.for_repo(workspace, repo, remote ++ req) do
      {:ok, %{} = credential} ->
        {:ok, credential}

      {:error, reason} ->
        {:error, {:story_push_credential_unusable, repo, HostCredential.format_error(reason)}}

      {:ok, nil} ->
        {:error, {:story_push_credential_missing, repo}}
    end
  end

  # Only `:unprotected` continues (§6.3).
  defp unprotected(workspace, repo, ref, url) do
    case BranchProtection.check(workspace, repo, ref, remote_url: url) do
      :unprotected -> :ok
      {:protected, why} -> {:error, {:protected_branch, ref, why}}
      {:unknown, why} -> {:error, {:branch_protection_unknown, ref, why}}
    end
  end

  # The epic's own branch, cut from `origin/<ref>`: checking out the story
  # branch itself would fail whenever another worktree has it.
  defp worktree(%Issue{} = epic, repo_path, ref) do
    branch = BranchNamer.derive(epic)
    opts = [layout: :linked_worktree, seed: false]

    created =
      with {:error, _} = error <- Worktree.create(repo_path, branch, ref, opts),
           {:error, _} <- Worktree.attach(repo_path, branch, opts),
           do: error

    with {:ok, path} <- created,
         :ok <- Git.refresh(path, ref) do
      {:ok, path, branch}
    else
      {:error, reason} -> {:error, {:provisioning_failed, reason}}
    end
  end

  # The epic's `reference_repos`, or else the workspace's other repos at their
  # default branch (§9, question 4).
  defp build_mounts(%Issue{} = epic, story) do
    repo_path = &Dispatch.resolve_repo_path(epic, &1)
    scope_key = @scope_prefix <> epic.id

    with {:ok, entries} <- ReferenceRepos.effective(epic),
         entries = if(entries == [], do: other_repos(epic, story), else: entries),
         {:ok, mounts} <- ReferenceMounts.resolve(entries, repo_path),
         {:ok, built} <- ReferenceMounts.build(scope_key, mounts, repo_path) do
      {:ok, scope_key, built}
    end
  end

  defp other_repos(%Issue{workspace_id: workspace_id} = epic, story) do
    for repo <- IssueRepo.configured_repos(workspace_id), repo != story.repo do
      %{repo: repo, ref: "origin/" <> default_branch(epic, repo), source: :epic_pair}
    end
  end

  # The first default-branch candidate the checkout's origin has.
  defp default_branch(%Issue{} = epic, repo) do
    candidates = StoryContext.default_branches(epic.workspace_id, repo)
    path = Dispatch.resolve_repo_path(epic, repo)

    configured = Mergers.base_branch(workspace(epic.workspace_id), repo)

    Enum.find(candidates, configured || hd(candidates), fn branch ->
      is_binary(path) and File.dir?(path) and Git.remote_branch?(path, branch)
    end)
  end

  @doc "The read-only reference mounts of an epic pair session."
  @spec mounts(Session.t()) :: [Archeto.Worker.ReferenceMount.t()]
  def mounts(%Session{pair_context: %{"mounts" => refs, "mount_scope" => key}}) do
    for mount <- ReferenceMounts.from_refs(refs),
        do: %{mount | mount_path: ReferenceMounts.mount_path(key, mount)}
  end

  def mounts(%Session{}), do: []

  # ---- the end of a session ------------------------------------------------

  @doc """
  Which of the mount scope `names` no sweep may remove: those of live epic pair
  sessions, and every epic pair scope when the sessions cannot be read. The
  database is read only when there is such a scope.
  """
  @spec kept_scopes([String.t()]) :: [String.t()]
  def kept_scopes(names) do
    case Enum.filter(names, &String.starts_with?(&1, @scope_prefix)) do
      [] -> []
      ours -> live_scopes(ours)
    end
  end

  defp live_scopes(ours) do
    Session
    |> Ash.Query.filter(kind == :pair and status != :ended)
    |> Ash.read!()
    |> Enum.filter(&epic?/1)
    |> Enum.map(&ReferenceMounts.scope(&1.pair_context["mount_scope"]))
  rescue
    error ->
      Logger.warning(
        "Sessions.EpicPair: keeping every epic pair mount; could not read the sessions: " <>
          Exception.message(error)
      )

      ours
  end

  @doc """
  Drop what an ended session held: its reference mounts and any promotion
  confirmation waiting for it. Called by `Archeto.Sessions.mark_ended/2`, so it
  holds for every way a session ends.
  """
  @spec ended(Session.t()) :: :ok
  def ended(%Session{} = session) do
    if epic?(session) do
      :ok = ReferenceMounts.remove(session.pair_context["mount_scope"])
      :ok = PromotionGrants.drop(session.id)
    end

    :ok
  end

  # ---- promotion -----------------------------------------------------------

  @doc """
  The operator's confirmation that the epic's live pair session may promote
  `child_id` out of Backlog, once (operator ruling on design §9 question 5).
  Only an operator surface calls this.

  `{:error, :no_pair_session}`, `:not_in_subtree` or `:not_in_backlog`.
  """
  @spec confirm_promotion(String.t(), String.t()) :: :ok | {:error, term()}
  def confirm_promotion(epic_id, child_id) when is_binary(epic_id) and is_binary(child_id) do
    with {:ok, session} <- live_epic_session(epic_id),
         true <- child_id != epic_id and Dependencies.in_parent_subtree?(epic_id, child_id),
         {:ok, %Issue{state: :backlog}} <- Ash.get(Issue, child_id) do
      PromotionGrants.grant(session.id, child_id)
    else
      false -> {:error, :not_in_subtree}
      {:ok, %Issue{}} -> {:error, :not_in_backlog}
      {:error, :no_pair_session} = error -> error
      {:error, _} -> {:error, :issue_not_found}
    end
  end

  @doc """
  The Backlog tickets under the epic — what `confirm_promotion/2` accepts —
  by id.
  """
  @spec promotable(String.t()) :: [Issue.t()]
  def promotable(epic_id) when is_binary(epic_id) do
    ids = descendant_ids([epic_id], MapSet.new([epic_id]), [])

    Issue
    |> Ash.Query.filter(id in ^ids and state == :backlog)
    |> Ash.Query.sort(id: :asc)
    |> Ash.read!()
  end

  # Level by level down `parent_of`, never revisiting, so a cycle ends.
  defp descendant_ids([], _seen, acc), do: acc

  defp descendant_ids(parents, seen, acc) do
    children =
      Dependency
      |> Ash.Query.filter(type == :parent_of and from_issue_id in ^parents)
      |> Ash.read!()
      |> Enum.map(& &1.to_issue_id)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(seen, &1))

    descendant_ids(children, Enum.into(children, seen), children ++ acc)
  end

  defp live_epic_session(epic_id) do
    with {:ok, session} <- Pair.live_session(epic_id),
         true <- epic?(session) do
      {:ok, session}
    else
      _ -> {:error, :no_pair_session}
    end
  end

  # ---- Done ----------------------------------------------------------------

  @doc """
  Done, in the order of §6.4. A refusal changes nothing on the forge and leaves
  the session open. Returns `{:ok, %{route: :pushed, sha: ...}}`, or
  `{:ok, %{route: :no_changes}}` for a session without commits of its own,
  which ends and leaves the story reminder.

  Run by `Archeto.Sessions.Pair.finish/2`. `:git_env` adds environment to the
  fetch and push, for tests.
  """
  @spec finish(Session.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def finish(%Session{pair_context: context} = session, opts) do
    with {:ok, epic} <- fetch_epic(session.issue_id),
         :ok <- unchanged_story(epic, context),
         :ok <- on_branch(session.cwd, context["branch"]),
         :ok <- committed(session.cwd, context["ref"]) do
      workspace = workspace(epic.workspace_id)
      git_env = Keyword.get(opts, :git_env, [])

      case Git.with_scratch(&push_commits(&1, session, workspace, git_env)) do
        {:ok, :no_changes} ->
          {:ok, %{route: :no_changes, session: Pair.end_session(session, opts)}}

        {:ok, {:pushed, sha}} ->
          {:ok, settle(epic, session, sha, opts)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp fetch_epic(issue_id) do
    with {:ok, epic} <- Ash.get(Issue, issue_id),
         true <- Pair.eligible?(epic) do
      {:ok, epic}
    else
      false -> {:error, {:not_finishable, Ash.get!(Issue, issue_id).state}}
      {:error, _} -> {:error, :issue_not_found}
    end
  end

  # A re-bound epic would otherwise have its session push to the old branch.
  defp unchanged_story(%Issue{} = epic, context) do
    case StoryContext.of_epic(epic) do
      %{repo: repo, ref: ref, path: path} ->
        if {repo, ref, path} == {context["repo"], context["ref"], context["path"]},
          do: :ok,
          else: {:error, :story_context_changed}

      nil ->
        {:error, :story_context_changed}
    end
  end

  defp on_branch(worktree, branch) do
    case Worktree.current_branch(worktree) do
      {:ok, ^branch} -> :ok
      {:ok, other} -> {:error, {:commit_gate, {:wrong_branch, other, branch}}}
      {:error, reason} -> {:error, {:commit_gate, {:git_failed, reason}}}
    end
  end

  # Nothing uncommitted. Whether there is anything to push is asked of the
  # forge's tip, afterwards.
  defp committed(worktree, ref) do
    case Worktree.completion_state(worktree, "origin/" <> ref) do
      {:ok, :uncommitted} -> {:error, {:commit_gate, :uncommitted}}
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:commit_gate, {:git_failed, reason}}}
    end
  end

  defp push_commits(scratch, %Session{pair_context: context} = session, workspace, git_env) do
    %{"ref" => ref, "url" => url, "branch" => branch} = context

    with {:ok, _head} <- took(Git.take_head(scratch, session.cwd, branch)),
         {:ok, base} <- base(scratch, url, ref, git_env),
         {:ok, count} <- took(Git.own_commits(scratch)) do
      if count == 0 do
        {:ok, :no_changes}
      else
        rebase_check_push(scratch, session, workspace, base, git_env)
      end
    end
  end

  defp rebase_check_push(scratch, session, workspace, base, git_env) do
    %{"ref" => ref, "url" => url, "branch" => branch, "repo" => repo} = session.pair_context

    with :ok <- rebase(session.cwd, scratch, base, ref),
         {:ok, head} <- took(Git.take_head(scratch, session.cwd, branch)),
         :ok <- no_injected_config(scratch),
         :ok <- inside_folder(scratch, session.pair_context["path"]),
         {:ok, credential} <- credential(workspace, repo, url),
         :ok <- unprotected(workspace, repo, ref, url),
         :ok <- push(scratch, url, ref, credential, git_env) do
      {:ok, {:pushed, head}}
    end
  end

  defp took({:ok, _} = ok), do: ok
  defp took({:error, reason}), do: {:error, {:commit_gate, {:git_failed, reason}}}

  defp base(scratch, url, ref, git_env) do
    case Git.take_base(scratch, url, ref, git_env) do
      {:ok, sha} -> {:ok, sha}
      {:error, {:git_failed, message}} -> {:error, {:story_fetch_failed, ref, message}}
    end
  end

  defp rebase(worktree, scratch, base, ref) do
    case Git.rebase(worktree, scratch, base) do
      :ok -> :ok
      {:error, :conflict} -> {:error, {:rebase_conflict, ref}}
      {:error, reason} -> {:error, {:commit_gate, {:git_failed, reason}}}
    end
  end

  defp no_injected_config(scratch) do
    if Git.injected_config?(scratch),
      do: {:error, {:commit_gate, :secret_in_commit}},
      else: :ok
  end

  defp inside_folder(scratch, folder) do
    case Git.touched_paths(scratch) do
      {:ok, paths} ->
        case Enum.reject(paths, &String.starts_with?(&1, folder <> "/")) do
          [] -> :ok
          outside -> {:error, {:outside_story_context_path, outside}}
        end

      {:error, reason} ->
        {:error, {:commit_gate, {:git_failed, reason}}}
    end
  end

  defp push(scratch, url, ref, credential, git_env) do
    case Git.push(scratch, url, ref, HostCredential.push_env(credential) ++ git_env) do
      :ok ->
        :ok

      {:error, {:git_failed, message}} ->
        {:error, {:story_push_failed, redact(message, credential)}}
    end
  end

  defp redact(message, %{redact: values}),
    do: Enum.reduce(values, message, &String.replace(&2, &1, "[REDACTED]"))

  defp redact(message, _), do: message

  # The push is done: nothing below may turn it into a refusal.
  defp settle(%Issue{} = epic, %Session{} = session, sha, opts) do
    mark_rows(epic, session, sha)
    run_id = record_run(epic, session)

    %{route: :pushed, sha: sha, run_id: run_id, session: Pair.end_session(session, opts)}
  end

  # Only the rows open when the session started: a landing since then is one
  # nobody in the session has read.
  defp mark_rows(%Issue{} = epic, %Session{} = session, sha) do
    ids = session.pair_context["story_rows"] || []

    case StoryContextUpdates.mark_handled(epic.id, {:rows, ids},
           by: "epic pair session #{session.id}",
           note: "pushed #{String.slice(sha, 0, 12)}"
         ) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Sessions.EpicPair: pushed #{epic.id} but could not mark its story updates " <>
            "handled: #{inspect(reason)}"
        )
    end
  end

  defp record_run(%Issue{} = epic, %Session{} = session) do
    attrs = %{
      task_id: epic.id,
      base_task_id: epic.id,
      task_title: epic.title,
      repo: session.pair_context["repo"],
      workspace_id: epic.workspace_id,
      kind: :implement,
      role: @run_role,
      state: :finished,
      outcome: :succeeded,
      provider: "claude",
      session_id: session.provider_session_id,
      started_at: session.started_at,
      completed_at: DateTime.utc_now()
    }

    case Ash.create(Run, attrs) do
      {:ok, run} ->
        run.id

      {:error, reason} ->
        Logger.warning(
          "Sessions.EpicPair: pushed #{epic.id} but could not record the run: " <>
            inspect(reason)
        )

        nil
    end
  end

  defp workspace(workspace_id) do
    case Ash.get(Workspace, workspace_id) do
      {:ok, workspace} -> workspace
      {:error, _} -> nil
    end
  end
end
