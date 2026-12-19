defmodule Archeto.ReviewGate.SendBackDispatchTest do
  @moduledoc """
  `review_gate_resolve decision=send_back` used to be a pure record: the ticket
  stayed Active, holding a slot, with no run, until someone ran `arb worker
  resume` by hand (bd-8hjmql, bd-7n30mb; bd-6pv63n). A send_back now dispatches
  the implementer again (`Archeto.ReviewGate.SendBackDispatch`), or says why it
  did not.
  """

  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.ReviewGate.Resolutions
  alias Archeto.Tasks.{Issue, ReviewPark, Workspace}
  alias Archeto.Workers.Run

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{name: "sb-#{System.unique_integer([:positive])}", prefix: "sb"})

    {:ok, task} =
      Ash.create(Issue, %{title: "sent back", workspace_id: ws.id, issue_type: :feature})

    task = put_state!(task, :active)
    {:ok, task: task, ws: ws}
  end

  defp run!(ctx, task_id, attrs) do
    Ash.create!(
      Run,
      Map.merge(
        %{
          task_id: task_id,
          base_task_id: ctx.task.id,
          repo: "arbiter",
          workspace_id: ctx.ws.id,
          state: :finished,
          started_at: DateTime.utc_now(),
          output_lines: []
        },
        attrs
      )
    )
  end

  # Records the dispatch the resolution makes instead of starting an agent.
  defp recording_dispatch(result \\ nil) do
    me = self()

    fn task_id, opts ->
      send(me, {:dispatched, task_id, opts})
      result || {:ok, %{task_id: task_id, run_id: "run-1"}}
    end
  end

  defp send_back(ctx, opts) do
    Resolutions.record_with_dispatch(
      %{task_id: ctx.task.id, decision: "send_back", reasoning: "address the findings"},
      opts
    )
  end

  test "a gate whose last fix round was interrupted gets a fix round dispatched", ctx do
    run!(ctx, ctx.task.id, %{role: "base", kind: :implement, outcome: :succeeded})

    run!(ctx, ctx.task.id <> "#review#impl1", %{
      role: "impl",
      kind: :implement,
      outcome: :interrupted,
      failure_reason: "server shutdown"
    })

    assert {:ok, resolution, {:dispatched, _}} =
             send_back(ctx, dispatch_fun: recording_dispatch())

    assert resolution.decision == :send_back
    assert_received {:dispatched, id, _opts}
    assert id == ctx.task.id
  end

  test "the same after a commit_gate_no_changes park", ctx do
    run!(ctx, ctx.task.id, %{role: "base", kind: :implement, outcome: :succeeded})
    {:ok, _, _} = ReviewPark.park(ctx.task.id, :commit_gate_no_changes)

    assert {:ok, _resolution, {:dispatched, _}} =
             send_back(ctx, dispatch_fun: recording_dispatch())

    assert_received {:dispatched, id, _opts}
    assert id == ctx.task.id
  end

  test "a dispatch that fails is reported with its reason, not swallowed", ctx do
    assert {:ok, %{decision: :send_back}, {:error, message}} =
             send_back(ctx, dispatch_fun: recording_dispatch({:error, :no_outpost}))

    assert message =~ "no_outpost" or message =~ "worktree"
    assert Resolutions.list(ctx.task.id) |> length() == 1
  end

  test "a deferred dispatch is reported as deferred", ctx do
    assert {:ok, _, {:deferred, _}} =
             send_back(ctx, dispatch_fun: recording_dispatch({:ok, %{deferred: true}}))
  end

  test "a live gate process owns the next round: nothing is dispatched (no double run)", ctx do
    {:ok, _} = Registry.register(Archeto.Worker.GateRegistry, ctx.task.id, nil)

    assert {:ok, _resolution, {:skipped, :gate_live}} =
             send_back(ctx, dispatch_fun: recording_dispatch())

    refute_received {:dispatched, _, _}
  end

  test "two send_backs in a row dispatch once: the second sees the first's worker", ctx do
    # The stub models Dispatch.resume's own guard: the first call "starts" a worker.
    me = self()
    {:ok, flag} = Agent.start_link(fn -> false end)

    dispatch = fn task_id, _opts ->
      case Agent.get_and_update(flag, &{&1, true}) do
        false ->
          send(me, {:dispatched, task_id})
          {:ok, %{task_id: task_id}}

        true ->
          {:error, {:worker_active, :working}}
      end
    end

    assert {:ok, _, {:dispatched, _}} = send_back(ctx, dispatch_fun: dispatch)
    assert {:ok, _, {:skipped, :worker_active}} = send_back(ctx, dispatch_fun: dispatch)
    assert_received {:dispatched, _}
    refute_received {:dispatched, _}
  end

  test "a ticket that is not In progress is not dispatched, and says why", ctx do
    closed = put_state!(ctx.task, :closed)

    assert {:ok, _, {:skipped, {:not_in_progress, :closed}}} =
             Resolutions.record_with_dispatch(
               %{task_id: closed.id, decision: "send_back", reasoning: "too late"},
               dispatch_fun: recording_dispatch()
             )
  end

  test "reject and the notes/commit gates' send_back follow the same rule", ctx do
    assert {:ok, _, {:dispatched, _}} =
             Resolutions.record_with_dispatch(
               %{
                 task_id: ctx.task.id,
                 decision: "send_back",
                 gate: "notes_gate",
                 reasoning: "write the notes"
               },
               dispatch_fun: recording_dispatch()
             )

    assert {:ok, _, :none} =
             Resolutions.record_with_dispatch(
               %{task_id: ctx.task.id, decision: "reject", reasoning: "abandon"},
               dispatch_fun: recording_dispatch()
             )
  end

  test "dispatch/2 is skipped when ruling_resume is :off", ctx do
    Application.put_env(:archeto, :ruling_resume, :off)
    on_exit(fn -> Application.put_env(:archeto, :ruling_resume, :sync) end)

    assert {:ok, _, {:skipped, :disabled}} = send_back(ctx, dispatch_fun: recording_dispatch())
    refute_received {:dispatched, _, _}
  end

  describe "merge-permitting rulings say what they did" do
    test "an amend on a ticket not parked on the gate is skipped, with the reason", ctx do
      assert {:ok, _, {:skipped, {:not_parked_on_the_gate, :active}} = outcome} =
               Resolutions.record_with_dispatch(
                 %{
                   task_id: ctx.task.id,
                   decision: "accept_as_is",
                   reasoning: "ship it",
                   head_sha: "abc123"
                 },
                 []
               )

      assert %{status: "skipped", reason: reason} = Resolutions.serialize_outcome(outcome)
      assert reason =~ "not parked on the gate"
    end
  end
end
