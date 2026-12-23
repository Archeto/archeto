defmodule Archeto.Worker.StoryBranchGit do
  @moduledoc """
  The git an epic pair session's open and Done run on the server (bd-3u5jb2,
  `docs/design/story-planning-support.md` §6.4).

  The session's worktree is writable by the session, config and replace refs
  included. So the commits are taken into a bare repo the server has just
  created, checked there, and pushed from there: what was checked is exactly
  what is pushed, to the URL recorded when the session opened, never forced.

  In that repo `@head` is the session's branch and `@base` is the story branch
  as the forge has it now.
  """

  alias Archeto.Nodes.Checkout.Git, as: SafeGit
  alias Archeto.Worker.ReleaseEnv
  alias Archeto.Worker.Worktree

  @head "refs/heads/arb-head"
  @base "refs/heads/arb-base"

  @type env :: [{String.t(), String.t() | nil}]

  # For git run in the worktree: no hooks, no fsmonitor, no replace refs.
  @worktree_flags ~w(-c core.hooksPath=/dev/null -c core.fsmonitor=false -c gc.auto=0)
  @remote_flags @worktree_flags ++ ~w(-c protocol.ext.allow=never)

  @doc "Where a push from `repo_path` goes: `origin`'s push URL, else its URL."
  @spec push_url(Path.t()) :: {:ok, String.t()} | :none
  def push_url(repo_path) do
    Enum.find_value(["remote.origin.pushurl", "remote.origin.url"], :none, fn key ->
      case git(repo_path, ["config", "--get", key]) do
        {:ok, url} when url != "" -> {:ok, url}
        _ -> nil
      end
    end)
  end

  @doc "Run `fun` with the path of a new, empty bare repo, removed afterwards."
  @spec with_scratch((Path.t() -> result)) :: result | {:error, term()} when result: term()
  def with_scratch(fun) when is_function(fun, 1) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "arb-epic-pair-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    try do
      with {:ok, _} <- SafeGit.run(["init", "-q", "--bare", dir]),
           {:ok, _} <- SafeGit.run(["symbolic-ref", "HEAD", @head], git_dir: dir) do
        fun.(dir)
      end
    after
      _ = File.rm_rf(dir)
    end
  end

  @doc "Take `branch` of `worktree` into the scratch repo as its head; returns the sha."
  @spec take_head(Path.t(), Path.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def take_head(scratch, worktree, branch) do
    refspec = "+refs/heads/#{branch}:#{@head}"

    with {:ok, _} <-
           SafeGit.run(["fetch", "-q", "--no-tags", worktree, refspec], git_dir: scratch),
         do: SafeGit.run(["rev-parse", "--verify", @head], git_dir: scratch)
  end

  @doc """
  Fetch the story branch `ref` from `url` into the scratch repo as its base;
  returns the sha. `env` authenticates, as for a push.
  """
  @spec take_base(Path.t(), String.t(), String.t(), env()) ::
          {:ok, String.t()} | {:error, {:git_failed, String.t()}}
  def take_base(scratch, url, ref, env) do
    refspec = "+refs/heads/#{ref}:#{@base}"

    with {:ok, _} <-
           git(scratch, @remote_flags ++ ["fetch", "-q", "--no-tags", "--", url, refspec], env),
         do: git(scratch, ["rev-parse", "--verify", @base])
  end

  @doc "How many commits the head has that the base does not."
  @spec own_commits(Path.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def own_commits(scratch) do
    with {:ok, count} <-
           SafeGit.run(["rev-list", "--count", "#{@base}..#{@head}"], git_dir: scratch),
         do: {:ok, String.to_integer(count)}
  end

  @doc """
  Rebase the worktree's branch onto the base the scratch repo holds. A conflict
  is aborted, leaving the branch as it was.
  """
  @spec rebase(Path.t(), Path.t(), String.t()) ::
          :ok | {:error, :conflict | {:git_failed, String.t()}}
  def rebase(worktree, scratch, base_sha) do
    with {:ok, _} <- git(worktree, ["fetch", "-q", "--no-tags", "--", scratch, @base]) do
      case git(worktree, @worktree_flags ++ ["rebase", "--no-rebase-merges", base_sha]) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          {:ok, unmerged} = git(worktree, ["diff", "--name-only", "--diff-filter=U"])
          _ = git(worktree, @worktree_flags ++ ["rebase", "--abort"])
          if unmerged == "", do: {:error, reason}, else: {:error, :conflict}
      end
    end
  end

  @doc """
  Every path any commit between base and head touches, commit by commit, so a
  change a later commit reverts is listed too. A rename lists both names.
  `{:error, :merge_commit}` when there is a merge commit, whose content no
  per-commit diff shows.
  """
  @spec touched_paths(Path.t()) :: {:ok, [String.t()]} | {:error, term()}
  def touched_paths(scratch) do
    range = "#{@base}..#{@head}"

    with {:ok, ""} <- SafeGit.run(["rev-list", "--merges", range], git_dir: scratch),
         {:ok, shas} <- SafeGit.run(["rev-list", range], git_dir: scratch) do
      shas
      |> String.split("\n", trim: true)
      |> Enum.reduce_while({:ok, []}, &commit_paths(scratch, &1, &2))
      |> case do
        {:ok, paths} -> {:ok, paths |> Enum.uniq() |> Enum.sort()}
        error -> error
      end
    else
      {:ok, _merges} -> {:error, :merge_commit}
      error -> error
    end
  end

  defp commit_paths(scratch, sha, {:ok, acc}) do
    args = ~w(diff-tree -r -z --root --no-commit-id --name-only --no-renames) ++ [sha]

    case SafeGit.run(args, git_dir: scratch) do
      {:ok, out} -> {:cont, {:ok, String.split(out, <<0>>, trim: true) ++ acc}}
      error -> {:halt, error}
    end
  end

  @doc "Whether a commit between base and head carries injected agent config or a token."
  @spec injected_config?(Path.t()) :: boolean()
  def injected_config?(scratch) do
    {:ok, injected?} = Worktree.has_injected_config_in_commits?(scratch, @base)
    injected?
  end

  @doc "Push the head to `ref` at `url`. Never forced: a moved branch is rejected."
  @spec push(Path.t(), String.t(), String.t(), env()) :: :ok | {:error, {:git_failed, String.t()}}
  def push(scratch, url, ref, env) do
    args = ["push", "--no-verify", "--", url, "#{@head}:refs/heads/#{ref}"]

    with {:ok, _} <- git(scratch, @remote_flags ++ args, env), do: :ok
  end

  @doc """
  Move a worktree with nothing uncommitted and nothing unpushed to the story
  branch's current tip. Any other worktree is left as it is.
  """
  @spec refresh(Path.t(), String.t()) :: :ok | {:error, term()}
  def refresh(worktree, ref) do
    with {:ok, ""} <- git(worktree, ["status", "--porcelain"]),
         {:ok, "0"} <-
           git(worktree, ["rev-list", "--count", "HEAD", "--not", "--remotes=origin"]),
         {:ok, _} <- git(worktree, @worktree_flags ++ ["reset", "-q", "--hard", "origin/" <> ref]) do
      :ok
    else
      {:ok, _unpushed_or_dirty} -> :ok
      error -> error
    end
  end

  @doc "Whether the checkout at `repo_path` tracks `origin/<branch>`."
  @spec remote_branch?(Path.t(), String.t()) :: boolean()
  def remote_branch?(repo_path, branch) do
    args = ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/" <> branch]
    match?({:ok, _}, git(repo_path, args))
  end

  defp git(dir, args, env \\ []) do
    env =
      Enum.reduce(env, [{"GIT_TERMINAL_PROMPT", "0"}, {"GIT_NO_REPLACE_OBJECTS", "1"}], fn
        {name, value}, acc -> List.keystore(acc, name, 0, {name, value})
      end)

    case ReleaseEnv.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _status} -> {:error, {:git_failed, String.trim(out)}}
    end
  rescue
    e in ErlangError -> {:error, {:git_failed, Exception.message(e)}}
  end
end
