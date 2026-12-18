defmodule Archeto.ReviewGate.SendBackDispatch do
  @moduledoc """
  A `send_back` resolution puts an implementer back on the ticket.

  `review_gate_resolve decision=send_back` used to be a pure record: it said
  "another review round follows the implementer's next completion" and then
  dispatched nobody. When the gate had escalated out of a fix round that was
  killed (`interrupted`, SIGTERM) or had parked `commit_gate_no_changes`, no
  gate process was left to pick the ruling up either, so the ticket sat In
  progress, holding its slot, with no run, until someone ran `arb worker
  resume` by hand (bd-8hjmql, bd-7n30mb; bd-6pv63n). A coordinator is entitled to
  read "recorded" as "handled".

  `dispatch/2` is what the resolution does after it is recorded: the same resume
  `arb worker resume` makes (`Archeto.Worker.Dispatch.resume_task/2`, whose prompt
  carries the ruling through `Archeto.Worker.SendBackBrief`). It answers with
  what happened — never silence:

    * `{:dispatched, result}` — an implementer was started.
    * `{:deferred, result}` — the primary is at its cap; the resume is queued.
    * `{:skipped, reason}` — nothing to do, and why: `:gate_live` (a gate
      process still owns the next round; dispatching too would run two),
      `:worker_live` / `:worker_active` (an agent is already on the ticket),
      `{:not_in_progress, state}`, `:no_ticket`, `:disabled`.
    * `{:error, message}` — it could not be dispatched (no worktree, no free
      seat, ...), in words an operator can act on.

  A prior `amend` / `accept_as_is` is revoked first (`RulingResume.revoke/1`), so
  a Merging ticket is back In progress before the implementer is started.
  """

  require Logger

  alias Archeto.ReviewGate.{Resolution, RulingResume}
  alias Archeto.Tasks.Issue
  alias Archeto.Worker
  alias Archeto.Worker.{Dispatch, ResumeSlot}

  @type outcome ::
          {:dispatched, term()}
          | {:deferred, term()}
          | {:skipped, term()}
          | {:error, String.t()}

  @doc """
  Dispatch the implementer a `send_back` `resolution` asks for.

  Options: `:dispatch_fun` — `(task_id, opts -> {:ok, map} | {:error, term})`,
  default `Archeto.Worker.Dispatch.resume_task/2` (test seam).
  """
  @spec dispatch(Resolution.t(), keyword()) :: outcome()
  def dispatch(%Resolution{decision: :send_back} = resolution, opts \\ []) do
    if Application.get_env(:archeto, :ruling_resume, :async) == :off do
      {:skipped, :disabled}
    else
      do_dispatch(resolution, opts)
    end
  rescue
    e -> {:error, "could not dispatch the implementer: #{Exception.message(e)}"}
  catch
    :exit, reason -> {:error, "could not dispatch the implementer: #{inspect(reason)}"}
  end

  defp do_dispatch(%Resolution{task_id: task_id} = resolution, opts) do
    # Withdraw an earlier merge permission first: it takes a Merging ticket back
    # In progress, which the checks below read.
    _ = RulingResume.revoke(resolution)

    with {:ok, %Issue{} = task} <- fetch(task_id),
         :ok <- in_progress(task),
         :ok <- no_gate(task_id),
         :ok <- no_worker(task_id) do
      run(task_id, resolution, Keyword.get(opts, :dispatch_fun, &Dispatch.resume_task/2))
    else
      {:skip, why} -> {:skipped, why}
    end
  end

  defp fetch(task_id) do
    case Ash.get(Issue, task_id) do
      {:ok, %Issue{} = task} -> {:ok, task}
      _ -> {:skip, :no_ticket}
    end
  end

  defp in_progress(%Issue{state: state}) when state in [:active, :merging], do: :ok
  defp in_progress(%Issue{state: state}), do: {:skip, {:not_in_progress, state}}

  # A gate process that is still alive runs the next round itself; a second
  # implementer beside it is a double run.
  defp no_gate(task_id) do
    live =
      for {pid, _} <- Registry.lookup(Archeto.Worker.GateRegistry, task_id),
          Process.alive?(pid),
          do: pid

    if live == [], do: :ok, else: {:skip, :gate_live}
  rescue
    ArgumentError -> :ok
  end

  # A registered worker whose run has finished is a husk (an escalated gate fails
  # the run and nothing stops the process): `Dispatch.resume` replaces it.
  defp no_worker(task_id) do
    case Worker.whereis(task_id) do
      nil -> :ok
      pid -> if finished?(pid), do: :ok, else: {:skip, :worker_live}
    end
  end

  defp finished?(pid) do
    Worker.finished?(Worker.state(pid))
  catch
    :exit, _ -> true
  end

  defp run(task_id, %Resolution{} = resolution, dispatch_fun) do
    case dispatch_fun.(task_id, resume_opts(resolution)) do
      {:ok, %{deferred: true} = result} ->
        {:deferred, result}

      {:ok, result} ->
        {:dispatched, result}

      {:error, {:worker_active, _}} ->
        {:skipped, :worker_active}

      {:error, reason} ->
        Logger.warning("SendBackDispatch: task=#{task_id} not dispatched: #{inspect(reason)}")
        {:error, describe(task_id, reason)}
    end
  end

  defp resume_opts(%Resolution{actor: actor}), do: [actor: actor, resume_origin: :human]

  defp describe(_task_id, {:slot_cap_full, info}), do: ResumeSlot.refusal_message(info)

  defp describe(task_id, :no_outpost),
    do:
      "no preserved worktree for #{task_id} (:no_outpost); the send_back is recorded but " <>
        "nothing can be resumed — re-dispatch the ticket instead"

  defp describe(task_id, :shutting_down),
    do:
      "the server is draining; the send_back for #{task_id} is recorded, resume it after restart"

  defp describe(task_id, reason),
    do:
      "the send_back for #{task_id} is recorded but no implementer could be dispatched: " <>
        inspect(reason)
end
