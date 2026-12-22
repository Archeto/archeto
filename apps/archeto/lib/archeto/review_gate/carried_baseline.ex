defmodule Archeto.ReviewGate.CarriedBaseline do
  @moduledoc """
  Before anything starts a review, ask whether the head is already answered for
  (bd-bbep5l).

  A ticket's baseline — a coordinator's `accept_as_is` / `amend` ruling, or a
  ReviewGate APPROVE — is bound to a head. A sync of the target into the branch
  moves the head, and `Archeto.ReviewGate.BaselineCarry` carries the baseline
  across it when `Archeto.Mergers.SyncProof` proves nothing else changed. The
  Watchdog's merge guards do that; the paths that start a review did not, so an
  `awaiting_review` timeout auto-resume of a ruled ticket dispatched a fresh
  round on a head that was only the ruled one plus `main`, and the reviewer,
  which never saw the ruling, parked the ticket again.

  The paths that ask here:

    * the Watchdog's poll-ceiling timeout (`settle/1`);
    * every resume (`Archeto.Worker.Dispatch`, `resume_merge/3`), which is what
      the timeout auto-resume and the restart resume sweeps call;
    * the gate re-arms at boot (`Archeto.Worker.ReviewGate.rearm_pass/2`,
      `rearm_ci_wait/2`, `resume_merge/3`).

  Nothing here widens what a baseline covers: the head is the baseline's own, or
  one `BaselineCarry` proves and records. Anything else answers `:none` and the
  caller does what it did before.
  """

  alias Archeto.Mergers.SyncProof
  alias Archeto.ReviewGate.{BaselineCarry, MergeAuthorization, RulingResume}
  alias Archeto.Tasks.Issue
  alias Archeto.Worker.{ReleaseEnv, Worktree}

  @type baseline :: :ruling | :approval

  @type request :: %{
          required(:task_id) => String.t(),
          required(:head) => String.t() | nil,
          required(:repo_path) => String.t() | nil,
          required(:base) => String.t() | nil,
          optional(:workspace_id) => String.t() | nil
        }

  @type ref :: %{
          required(:worktree_path) => String.t(),
          required(:branch) => String.t(),
          required(:base) => String.t(),
          optional(:workspace_id) => String.t() | nil
        }

  @doc """
  Whether `head` stands under the ticket's baseline, carrying the baseline to it
  first when it is a proven clean sync of the baselined head.
  """
  @spec settle(request()) :: {:covered, baseline()} | :none
  def settle(%{task_id: task_id, head: head} = req)
      when is_binary(task_id) and is_binary(head) and head != "" do
    case on_head(task_id, head) do
      :none -> carry_to(req)
      covered -> covered
    end
  end

  def settle(_req), do: :none

  @doc """
  Put a ticket whose PR head its baseline covers back on the merge path instead
  of starting work on it. `{:ok, how}` when it went there, `:none` when nothing
  covers the head (or the ticket cannot re-enter the merge path).

  The head is the PR's: the branch on `origin` when the worktree holds nothing
  it lacks, since a forge-side sync never reaches the worktree. A worktree with
  unpushed work of its own keeps its own head as the question.

  Options: `:approvals?` (default true) — `false` honours rulings only, for a
  resume that was asked to do work on an approved head.
  """
  @spec resume_merge(String.t(), ref(), keyword()) :: {:ok, atom()} | :none
  def resume_merge(task_id, %{worktree_path: path} = ref, opts \\ []) do
    case Worktree.head_sha(path) do
      local when is_binary(local) and local != "" ->
        head = if baselined?(task_id), do: pr_head(ref, local), else: local

        with :none <- resume_on(task_id, ref, head, opts),
             true <- head != local do
          # The PR moved to something no baseline covers. A ruling on the
          # worktree's head still goes to the merge path, whose Watchdog names
          # both heads to the coordinator.
          RulingResume.resume_covering(task_id, local)
        else
          {:ok, _how} = resumed -> resumed
          _ -> :none
        end

      # An unreadable head matches no baseline (a ruling would read a nil head
      # as covered), so resume normally rather than skip the re-review.
      _ ->
        :none
    end
  end

  # ---- helpers --------------------------------------------------------------

  defp resume_on(task_id, ref, head, opts) do
    settled =
      settle(%{
        task_id: task_id,
        head: head,
        repo_path: ref.worktree_path,
        base: ref.base,
        workspace_id: Map.get(ref, :workspace_id)
      })

    case settled do
      {:covered, :ruling} ->
        RulingResume.resume_covering(task_id, head)

      {:covered, :approval} ->
        if Keyword.get(opts, :approvals?, true),
          do: RulingResume.resume_approval(task_id),
          else: :none

      :none ->
        :none
    end
  end

  defp on_head(task_id, head) do
    cond do
      MergeAuthorization.ruling_covering(task_id, head) -> {:covered, :ruling}
      approved_head(task_id) == head -> {:covered, :approval}
      true -> :none
    end
  end

  defp carry_to(%{task_id: task_id, head: head} = req) do
    with true <- baselined?(task_id),
         from when is_binary(from) <- BaselineCarry.baseline_head(task_id, head),
         {:carried, baseline, _proof} <-
           BaselineCarry.carry(%{
             task_id: task_id,
             workspace_id: Map.get(req, :workspace_id),
             from: from,
             to: head,
             repo_path: req.repo_path,
             base: req.base
           }) do
      {:covered, baseline}
    else
      # A concurrent carry (the Watchdog's) may have got there first.
      _ -> on_head(task_id, head)
    end
  end

  # Whether there is a baseline at all: what makes the remote fetch worth it.
  defp baselined?(task_id) do
    MergeAuthorization.standing_ruling(task_id) != nil or
      MergeAuthorization.approval_standing?(task_id)
  end

  # The head a standing APPROVE names, or nil.
  defp approved_head(task_id) do
    with true <- MergeAuthorization.approval_standing?(task_id),
         {:ok, %Issue{last_reviewed_sha: sha}} when is_binary(sha) and sha != "" <-
           Ash.get(Issue, task_id) do
      sha
    else
      _ -> nil
    end
  end

  defp pr_head(%{worktree_path: path, branch: branch, base: base}, local) do
    with {:ok, %{^branch => remote}} when remote != local <-
           Worktree.fetch_origin_tips(path, [branch, base]),
         true <- nothing_unpushed?(path, base, local, remote) do
      remote
    else
      _ -> local
    end
  end

  # Every commit of `local` is on `remote` or on the base, patch for patch (an
  # ancestor, or an older head the forge has since rebased).
  defp nothing_unpushed?(path, base, local, remote) do
    args = [
      "-C",
      path,
      "rev-list",
      "--count",
      "--cherry-pick",
      "--right-only",
      "#{remote}...#{local}",
      "^origin/#{base}"
    ]

    case ReleaseEnv.cmd("git", args, stderr_to_stdout: true) do
      {out, 0} ->
        String.trim(out) == "0" or
          match?({:ok, _, _}, SyncProof.verify(path, base, local, remote))

      _ ->
        false
    end
  end
end
