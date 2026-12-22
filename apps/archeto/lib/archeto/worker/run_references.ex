defmodule Archeto.Worker.RunReferences do
  @moduledoc """
  The read-only references of a ticket's runs (bd-6hu632,
  `docs/design/story-planning-support.md` §2.2): which commits a pass reads, and
  the mounts it gets.

  A fresh implementer dispatch resolves the ticket's effective references
  (`Archeto.Tasks.ReferenceRepos`) and records the pinned commits on the ticket
  (`review_gate_state["reference_refs"]`) and on the run. Reviewers, fix rounds
  and resumes read the pinned commits back and never look at the ref again. A
  ReviewGate that no dispatch pinned anything for resolves them once itself
  (`ensure_pinned/1`).
  """

  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.PullRequest
  alias Archeto.Tasks.ReferenceRepos
  alias Archeto.Worker.Dispatch
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Worker.ReviewGate
  alias Archeto.Workers.Run

  require Logger

  @state_key "reference_refs"

  @doc "The `repo_paths` lookup dispatch uses, as `ReferenceMounts` takes it."
  @spec repo_path_fun(Issue.t()) :: ReferenceMounts.repo_path_fun()
  def repo_path_fun(%Issue{} = task), do: &Dispatch.resolve_repo_path(task, &1)

  @doc "Resolve the ticket's effective references: fetch, pin and judge each tree."
  @spec resolve(Issue.t()) :: {:ok, [Archeto.Worker.ReferenceMount.t()]} | {:error, term()}
  def resolve(%Issue{} = task) do
    with {:ok, entries} <- ReferenceRepos.effective(task) do
      ReferenceMounts.resolve(entries, repo_path_fun(task))
    end
  end

  @doc """
  The mounts pinned for `task_id` (a synthetic pass id is read back to its
  ticket): the ticket's record, else that of the run `:resumed_from_run_id` names.
  """
  @spec pinned(String.t(), keyword()) :: [Archeto.Worker.ReferenceMount.t()]
  def pinned(task_id, opts \\ []) do
    base = ReviewGate.base_task_id(task_id)

    case Ash.get(Issue, base) do
      {:ok, %Issue{review_gate_state: %{@state_key => [_ | _] = refs}}} ->
        ReferenceMounts.from_refs(refs)

      _ ->
        ReferenceMounts.from_refs(run_refs(Keyword.get(opts, :resumed_from_run_id)))
    end
  end

  defp run_refs(nil), do: nil

  defp run_refs(run_id) do
    case Ash.get(Run, run_id) do
      {:ok, %Run{reference_refs: refs}} -> refs
      _ -> nil
    end
  end

  @doc """
  Record `mounts` as the ticket's pinned references. Writes nothing for a
  ticket that has none and never had any.
  """
  @spec record(String.t(), [Archeto.Worker.ReferenceMount.t()]) :: :ok
  def record(task_id, mounts) do
    stale? =
      case Ash.get(Issue, task_id) do
        {:ok, %Issue{review_gate_state: %{@state_key => _}}} -> true
        _ -> false
      end

    if mounts != [] or stale? do
      case PullRequest.record_review_gate(task_id, %{@state_key => ReferenceMounts.refs(mounts)}) do
        :ok ->
          :ok

        error ->
          Logger.warning(
            "RunReferences: could not record the pinned references of #{task_id}: " <>
              inspect(error)
          )
      end
    end

    :ok
  end

  @doc """
  Pin the references of `task_id`'s ticket when nothing has: resolve them once
  and record them, for a ReviewGate opened with no authoring run
  (`Worker.complete_without_author/2`). Pins already there are kept, and a
  ticket that cannot be read is left alone.
  """
  @spec ensure_pinned(String.t()) :: :ok | {:error, term()}
  def ensure_pinned(task_id) do
    base = ReviewGate.base_task_id(task_id)

    with [] <- pinned(base),
         {:ok, task} <- Ash.get(Issue, base) do
      with {:ok, mounts} <- resolve(task), do: record(base, mounts)
    else
      _ -> :ok
    end
  end

  @doc """
  Build `mounts` for the pass registered as `scope_key` (the worker's registry
  key) of `task`.
  """
  @spec build(Issue.t(), String.t(), [Archeto.Worker.ReferenceMount.t()]) ::
          {:ok, [Archeto.Worker.ReferenceMount.t()]} | {:error, term()}
  def build(_task, _scope_key, []), do: {:ok, []}

  def build(%Issue{} = task, scope_key, mounts),
    do: ReferenceMounts.build(scope_key, mounts, repo_path_fun(task))

  @doc """
  The pinned mounts of `task_id`'s ticket, built for the pass registered as
  `scope_key`. What a reviewer, fix round, fix pass or conflict pass mounts.
  """
  @spec prepare_pinned(String.t(), String.t()) ::
          {:ok, [Archeto.Worker.ReferenceMount.t()]} | {:error, term()}
  def prepare_pinned(task_id, scope_key) do
    case pinned(task_id) do
      [] ->
        {:ok, []}

      mounts ->
        case Ash.get(Issue, ReviewGate.base_task_id(task_id)) do
          {:ok, task} -> build(task, scope_key, mounts)
          {:error, error} -> {:error, error}
        end
    end
  end

  @doc "`opts` with the mounts applied to their `:security` policy, when they carry one."
  @spec apply_opts(keyword(), [Archeto.Worker.ReferenceMount.t()]) :: keyword()
  def apply_opts(opts, []), do: opts

  def apply_opts(opts, mounts),
    do: Keyword.replace_lazy(opts, :security, &apply_policy(&1, mounts))

  @doc """
  `meta` of a pass on `task_id`'s ticket with the pinned references: the pass's
  run row records them, and its worker removes its mounts when the run ends.
  """
  @spec put_meta(map(), String.t()) :: map()
  def put_meta(meta, task_id) do
    case pinned(task_id) do
      [] -> meta
      mounts -> Map.put(meta, :reference_refs, ReferenceMounts.refs(mounts))
    end
  end

  @doc """
  `:ok` when a pass of `task_id`'s ticket may run on `node` (`nil` is the
  primary). Node and pod transport of reference mounts is not built yet, so a
  pass that would leave the primary with references is refused.
  """
  @spec ensure_local(String.t(), map() | nil) ::
          :ok | {:error, {:reference_remote_unsupported, String.t()}}
  def ensure_local(_task_id, nil), do: :ok

  def ensure_local(task_id, node) do
    case pinned(task_id) do
      [] ->
        :ok

      _ ->
        {:error, {:reference_remote_unsupported, Map.get(node, :name) || "a node"}}
    end
  end

  @doc "`policy` with the mounts' paths, so every sandbox and adapter sees them."
  @spec apply_policy(struct(), [Archeto.Worker.ReferenceMount.t()]) :: struct()
  def apply_policy(policy, []), do: policy

  def apply_policy(policy, mounts),
    do: %{policy | reference_paths: ReferenceMounts.paths(mounts)}
end
