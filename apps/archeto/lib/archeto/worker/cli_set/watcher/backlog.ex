defmodule Archeto.Worker.CliSet.Watcher.Backlog do
  @moduledoc """
  Which publish-ledger entries `Archeto.Worker.CliSet.Watcher` republishes (bd-0bywqw).

  The ledger keeps one entry per `{repo, repo_path}`, and a `repo_path` under the
  worktree root is one run's checkout. Those pile up with every ticket ever worked, so
  republishing all of them after a restart took an hour. A checkout is kept only when
  its ticket has a run that is live or queued:

    * a live `worker_runs` row (any state but `:finished`),
    * the ticket is `queued`, or
    * the ticket holds a resume for capacity (`Archeto.Worker.HeldResume`).

  Every entry outside the worktree root (a repo's own checkout) is kept. A skipped
  checkout loses nothing: its next placement composes the image on demand.
  """

  alias Archeto.Config.Paths
  alias Archeto.Tasks.Issue
  alias Archeto.Worker.BranchNamer
  alias Archeto.Worker.HeldResume
  alias Archeto.Worker.Worktree
  alias Archeto.Workers.Run
  alias Archeto.Workers.RunState

  require Ash.Query

  @doc """
  The entries still worth republishing, in the order given, or `{:error, reason}` when
  the tickets and runs cannot be read.
  """
  @spec needed([map()]) :: {:ok, [map()]} | {:error, {:backlog_unreadable, String.t()}}
  def needed(entries) do
    root = Path.expand(Paths.worktree_root()) <> "/"

    if Enum.any?(entries, &checkout?(&1, root)) do
      wanted = wanted_checkouts()

      {:ok,
       Enum.filter(entries, fn entry ->
         not checkout?(entry, root) or
           MapSet.member?(wanted, Path.expand(repo_path(entry)))
       end)}
    else
      {:ok, entries}
    end
  rescue
    e -> {:error, {:backlog_unreadable, Exception.message(e)}}
  end

  defp checkout?(entry, root) do
    case repo_path(entry) do
      path when is_binary(path) -> String.starts_with?(Path.expand(path), root)
      _ -> false
    end
  end

  defp repo_path(%{ctx: ctx}), do: Map.get(ctx, :repo_path)

  # The checkouts (on disk) of every ticket with a live or queued run.
  defp wanted_checkouts do
    live = live_ticket_ids()
    ids = MapSet.to_list(live)

    Issue
    |> Ash.Query.filter(state in [:queued, :active] or id in ^ids)
    |> Ash.read!()
    |> Enum.filter(&(MapSet.member?(live, &1.id) or queued?(&1)))
    |> Enum.flat_map(&checkouts/1)
    |> Enum.filter(&File.dir?/1)
    |> MapSet.new(&Path.expand/1)
  end

  # A review or fix pass may run under its own task id; `base_task_id` names the ticket.
  defp live_ticket_ids do
    states = Enum.filter(RunState.states(), &RunState.live?/1)

    Run
    |> Ash.Query.filter(state in ^states)
    |> Ash.Query.select([:task_id, :base_task_id])
    |> Ash.read!()
    |> Enum.flat_map(&[&1.task_id, &1.base_task_id])
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp queued?(%Issue{state: :queued}), do: true
  defp queued?(%Issue{state: :active} = issue), do: HeldResume.stored_kind(issue) != nil
  defp queued?(_issue), do: false

  # The branch checkout, and the detached inspect checkout beside it.
  defp checkouts(%Issue{} = issue) do
    branch = BranchNamer.derive(issue)
    [Worktree.worktree_path(branch), Worktree.inspect_path(branch)]
  rescue
    # A ticket with no derivable branch has no checkout.
    ArgumentError -> []
  end
end
