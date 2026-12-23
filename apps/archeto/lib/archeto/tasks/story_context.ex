defmodule Archeto.Tasks.StoryContext do
  @moduledoc """
  The `story_context` of an epic (bd-2jtoqw,
  `docs/design/story-planning-support.md` §3): a planning folder,
  `%{"repo", "ref", "path", "bound_at"}`, on a story branch.

  Inheritance is computed at read, dispatch and review time by walking
  `:parent_of` edges upwards (`ReferenceRepos.ancestors/1`): the nearest epic
  that has one wins, and two equally near epics that disagree are ambiguous.
  Nothing is copied to children. `bound_at` is written by the server when the
  field goes from unset to set; landings before it do not count
  (`Archeto.Tasks.StoryContextUpdates`).
  """

  alias Archeto.Mergers
  alias Archeto.Nodes.Checkout.Git
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.IssueRepo
  alias Archeto.Tasks.ReferenceRepos
  alias Archeto.Tasks.RepoConfig
  alias Archeto.Tasks.Workspace
  alias Archeto.Worker.Dispatch
  alias Archeto.Worker.ReferenceMounts

  # An epic pair session pushes to the folder without review (§6.4), so it may
  # not be anywhere CI or git configuration lives.
  @forbidden_dirs ~w(.git .github .gitlab)

  @type effective :: %{
          repo: String.t(),
          ref: String.t(),
          path: String.t(),
          epic_ids: [String.t()]
        }

  # ---- validation ----------------------------------------------------------

  @doc """
  Normalise a submitted `story_context` (string or atom keys) for
  `workspace_id` into `%{"repo", "ref", "path"}`, `nil` for a removal, or
  `{:error, message}`. A submitted `bound_at` is ignored.
  """
  @spec normalize(term(), String.t() | nil) :: {:ok, map() | nil} | {:error, String.t()}
  def normalize(nil, _workspace_id), do: {:ok, nil}
  def normalize(value, _workspace_id) when value == %{}, do: {:ok, nil}

  def normalize(%{} = value, workspace_id) do
    with {:ok, repo, ref, path} <- fields(value),
         {:ok, key} <- repo_key(workspace_id, repo),
         {:ok, branch} <- branch(ref),
         :ok <- not_default(workspace_id, key, branch),
         {:ok, path} <- folder(path) do
      {:ok, %{"repo" => key, "ref" => branch, "path" => path}}
    end
  end

  def normalize(_value, _workspace_id), do: {:error, "must be a {repo, ref, path} map"}

  defp fields(value) do
    values = Enum.map([:repo, :ref, :path], &fetch(value, &1))

    if Enum.all?(values, &(is_binary(&1) and &1 != "")) do
      [repo, ref, path] = values
      {:ok, repo, ref, path}
    else
      {:error, "needs a non-empty \"repo\", \"ref\" and \"path\""}
    end
  end

  defp fetch(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp repo_key(workspace_id, repo) do
    case IssueRepo.configured_key(workspace_id, repo) do
      nil ->
        {:error,
         "#{inspect(repo)} is not a repo_paths key of the ticket's workspace " <>
           "(configured: #{Enum.join(IssueRepo.configured_repos(workspace_id), ", ")})"}

      key ->
        {:ok, key}
    end
  end

  # A story context names a branch, written `story/x`, `origin/story/x` or
  # `refs/heads/story/x`. Not a tag or a commit: a pair session pushes to it.
  defp branch(ref) do
    branch = ref |> strip("refs/heads/") |> strip("origin/")

    cond do
      not ReferenceRepos.valid_ref?(branch) or branch == "HEAD" ->
        {:error, "#{inspect(ref)} is not a valid branch name"}

      String.starts_with?(branch, "refs/") or
          Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, branch) ->
        {:error, "#{inspect(ref)} is not a branch"}

      true ->
        {:ok, branch}
    end
  end

  defp strip(ref, prefix), do: String.replace_prefix(ref, prefix, "")

  defp not_default(workspace_id, repo, branch) do
    if branch in default_branches(workspace_id, repo),
      do:
        {:error,
         "#{inspect(branch)} is the default branch of #{inspect(repo)}; " <>
           "a story context lives on a story branch"},
      else: :ok
  end

  @doc """
  What the forge calls the default branch (the checkout's `origin/HEAD`, else
  `main` and `master`), and the branch the workspace merges this repo's work
  into.
  """
  @spec default_branches(String.t() | nil, String.t()) :: [String.t()]
  def default_branches(workspace_id, repo) do
    config = workspace_config(workspace_id)

    configured = [
      config
      |> Map.get("repo_paths")
      |> Kernel.||(%{})
      |> RepoConfig.find_entry(repo)
      |> RepoConfig.repo_target_from_config(),
      Mergers.base_branch(%Workspace{config: config}, repo)
    ]

    head =
      case origin_head(workspace_id, repo) do
        nil -> ["main", "master"]
        branch -> [branch]
      end

    head ++ Enum.reject(configured, &is_nil/1)
  end

  defp origin_head(workspace_id, repo) do
    with path when is_binary(path) <-
           Dispatch.resolve_repo_path(%Issue{workspace_id: workspace_id}, repo),
         true <- File.dir?(path),
         {:ok, git_dir} <- Git.git_dir(path),
         {:ok, "origin/" <> branch} <-
           Git.run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], git_dir: git_dir) do
      branch
    else
      _ -> nil
    end
  end

  defp workspace_config(workspace_id) when is_binary(workspace_id) do
    case Ash.get(Workspace, workspace_id) do
      {:ok, %Workspace{config: %{} = config}} -> config
      _ -> %{}
    end
  end

  defp workspace_config(_), do: %{}

  # A repo-relative folder, without empty and `.` components.
  defp folder(path) do
    parts = path |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))

    cond do
      not String.valid?(path) or Regex.match?(~r/[\x00-\x1f\x7f]/, path) ->
        {:error, "the path must not contain control characters"}

      String.starts_with?(path, ["/", ":"]) ->
        {:error, "the path #{inspect(path)} must be relative to the repo root"}

      ".." in parts ->
        {:error, "the path #{inspect(path)} must not contain `..`"}

      parts == [] ->
        {:error, "the path may not be the repo root"}

      Enum.any?(parts, &(String.downcase(&1, :ascii) in @forbidden_dirs)) ->
        {:error, "the path may not lie under #{Enum.join(@forbidden_dirs, ", ")}"}

      true ->
        {:ok, Enum.join(parts, "/")}
    end
  end

  # ---- inheritance ---------------------------------------------------------

  @doc """
  The story context `issue` reads: its own when it is an epic with one, else
  the nearest ancestor epic's. `{:error, {:ambiguous_story_context, epic_ids}}`
  when two equally near epics disagree.
  """
  @spec effective(Issue.t()) ::
          {:ok, effective() | nil} | {:error, {:ambiguous_story_context, [String.t()]}}
  def effective(%Issue{} = issue) do
    case of_epic(issue) do
      nil -> inherited(issue)
      context -> {:ok, Map.put(context, :epic_ids, [issue.id])}
    end
  end

  defp inherited(issue) do
    issue
    |> ReferenceRepos.ancestors()
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.find_value({:ok, nil}, &level/1)
  end

  # nil when no epic at this distance has a story context.
  defp level(level) do
    bound = for {_, epic} <- level, context = of_epic(epic), do: {epic.id, context}

    case bound do
      [] ->
        nil

      [{_, context} | _] ->
        ids = bound |> Enum.map(&elem(&1, 0)) |> Enum.sort()

        if bound |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() == 1,
          do: {:ok, Map.put(context, :epic_ids, ids)},
          else: {:error, {:ambiguous_story_context, ids}}
    end
  end

  @doc "The `{repo, ref, path}` an epic carries itself, or nil."
  @spec of_epic(map()) :: %{repo: String.t(), ref: String.t(), path: String.t()} | nil
  def of_epic(%{issue_type: :epic, story_context: %{} = context}) do
    case fields(context) do
      {:ok, repo, ref, path} -> %{repo: repo, ref: ref, path: path}
      {:error, _} -> nil
    end
  end

  def of_epic(_), do: nil

  @doc """
  The reference mount entry of an effective story context: the folder, read
  first.
  """
  @spec reference_entry(effective()) :: ReferenceMounts.entry()
  def reference_entry(%{repo: repo, ref: ref, path: path}) do
    %{repo: repo, ref: "origin/" <> ref, subpath: path, source: :story_context, read_first?: true}
  end

  @doc """
  `effective/1` as the fields a single-ticket read carries:
  `effective_story_context`, and `story_context_error` when epics disagree
  (which a dispatch would refuse).
  """
  @spec payload(Issue.t()) :: map()
  def payload(%Issue{} = issue) do
    case effective(issue) do
      {:ok, context} ->
        %{effective_story_context: context}

      {:error, reason} ->
        %{
          effective_story_context: nil,
          story_context_error: ReferenceMounts.error_message(reason)
        }
    end
  end
end
