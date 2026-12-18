defmodule Archeto.Tasks.LifecycleBroadcastTest do
  @moduledoc """
  PG-5 (bd-5isz7d): a lifecycle transition announces itself on `"tasks"` exactly
  once, and only after its write has committed.

  On SQLite an action runs in no transaction, so a broadcast from an
  `after_action` hook followed a write that had already landed. On Postgres the
  action runs in a transaction and `after_action` is inside it: a subscriber
  reading the ticket from its own connection on hearing the news would read the
  old row. `Archeto.Tasks.Issue.broadcast_lifecycle/2` therefore defers to
  `Archeto.Repo.after_commit/1`.

  Each test checks the announcement twice: the `{:task_lifecycle, ...}` message
  itself (exactly one, carrying the new state), and the `task_state` event's
  telemetry, whose handler runs in the broadcasting process and so can see
  whether that process was still inside a transaction when it sent. Untagged:
  the property holds on both flavours.
  """
  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures

  alias Archeto.Repo
  alias Archeto.Tasks.Create
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  # {action, from, args, event announced, to}
  @transitions [
    {:promote, :backlog, %{acceptance_waived: "fixture"}, :updated, :queued},
    {:promote_to_ready, :backlog, %{acceptance_waived: "fixture"}, :updated, :queued},
    {:demote, :queued, %{}, :updated, :backlog},
    {:return_to_backlog, :queued, %{}, :updated, :backlog},
    {:start, :queued, %{}, :updated, :active},
    {:requeue, :active, %{}, :updated, :queued},
    {:open_pr, :active, %{pr_ref: "https://example.test/pull/9"}, :updated, :merging},
    {:return_to_work, :merging, %{}, :updated, :active},
    {:pr_closed, :merging, %{}, :updated, :active},
    {:await_verification, :active, %{}, :awaiting_verification, :verifying},
    {:close, :active, %{}, :closed, :closed},
    {:reopen, :closed, %{}, :reopened, :queued}
  ]

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "lifecycle-bcast-#{System.unique_integer([:positive])}",
        prefix: "lcb#{System.unique_integer([:positive])}"
      })

    :ok = Phoenix.PubSub.subscribe(Archeto.PubSub, "tasks")

    handler = "lifecycle-broadcast-#{inspect(self())}"

    :ok =
      :telemetry.attach(
        handler,
        [:archeto, :events, :broadcast],
        &__MODULE__.forward_task_state/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, ws: ws}
  end

  @doc false
  # Runs in the broadcasting process: `in_transaction?/0` is *its* state.
  def forward_task_state(_event, _measurements, %{topic: "task_state", event: event}, pid) do
    send(pid, {:task_state_sent, event.task_id, event.event, event.state, Repo.in_transaction?()})
  end

  def forward_task_state(_event, _measurements, _metadata, _pid), do: :ok

  describe "every lifecycle transition" do
    for {action, from, args, event, to} <- @transitions do
      @tag transition: action
      test "#{action} (#{from} → #{to}) announces #{event} once, after its commit", %{ws: ws} do
        issue = ws |> ticket!() |> put_state!(unquote(from))
        flush(issue.id)

        assert {:ok, %Issue{state: unquote(to)}} =
                 Ash.update(issue, unquote(Macro.escape(args)), action: unquote(action))

        assert_announced_once(issue.id, unquote(event), unquote(to))
      end
    end
  end

  describe "a transition inside a caller's transaction" do
    test "is announced once, after the outer transaction commits", %{ws: ws} do
      issue = ws |> ticket!() |> put_state!(:queued)
      id = issue.id
      flush(id)

      assert {:ok, :done} =
               Repo.transaction(fn ->
                 Ash.update!(issue, %{}, action: :start)
                 refute_received {:task_lifecycle, _, %Issue{id: ^id}}
                 :done
               end)

      assert_announced_once(id, :updated, :active)
    end

    test "is never announced when the outer transaction rolls back", %{ws: ws} do
      issue = ws |> ticket!() |> put_state!(:queued)
      flush(issue.id)

      assert {:error, :changed_my_mind} =
               Repo.transaction(fn ->
                 Ash.update!(issue, %{}, action: :start)
                 Repo.rollback(:changed_my_mind)
               end)

      id = issue.id
      refute_receive {:task_lifecycle, _, %Issue{id: ^id}}, 200
      refute_received {:task_state_sent, ^id, _, _, _}
      assert Ash.get!(Issue, id).state == :queued
    end
  end

  describe "Tasks.Create.run/2" do
    test "announces the new ticket once created and once updated, both after its commit",
         %{ws: ws} do
      assert {:ok, issue, _warnings} =
               Create.run(%{"title" => "created in one transaction", "workspace_id" => ws.id},
                 force: true
               )

      id = issue.id
      assert_receive {:task_lifecycle, :created, %Issue{id: ^id}}
      assert_receive {:task_state_sent, ^id, "created", _state, false}
      assert_receive {:task_lifecycle, :updated, %Issue{id: ^id}}
      assert_receive {:task_state_sent, ^id, "updated", _state, false}
      refute_receive {:task_lifecycle, _, %Issue{id: ^id}}, 100
    end
  end

  defp ticket!(ws) do
    Ash.create!(Issue, %{
      title: "ticket #{System.unique_integer([:positive])}",
      workspace_id: ws.id
    })
  end

  defp assert_announced_once(id, event, state) do
    assert_receive {:task_lifecycle, ^event, %Issue{id: ^id} = announced}
    assert announced.state == state

    event_name = to_string(event)
    state_name = to_string(state)

    assert_receive {:task_state_sent, ^id, ^event_name, ^state_name, in_transaction?}

    refute in_transaction?,
           "#{event} for #{id} was broadcast inside an open transaction, before its commit"

    refute_receive {:task_lifecycle, _, %Issue{id: ^id}}, 100
    refute_received {:task_state_sent, ^id, _, _, _}
  end

  defp flush(id) do
    receive do
      {:task_lifecycle, _, %Issue{id: ^id}} -> flush(id)
      {:task_state_sent, ^id, _, _, _} -> flush(id)
    after
      0 -> :ok
    end
  end
end
