defmodule ArchetoWeb.PairEntry do
  @moduledoc """
  The **Pair** actions on the ticket page (bd-7p6a9o): *Pair on this ticket*,
  and — while the ticket's pair session lives — *Done* and *End*.

  Each is one call into `Archeto.Sessions.Pair`, which owns the rules, plus
  the flash that tells the operator what happened: the session itself appears
  in the dock, a different LiveView, so a silent page would read as a dead
  button. The dock is reached the way the Refine button reaches it
  (`Archeto.Sessions.request_open/1`; see `ArchetoWeb.RefineEntry`).

  Done can run for minutes — the repo's pre-push checks — so the page starts
  it as an async task and reports through `done_result/2` when it lands.
  """

  use Phoenix.Component

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Archeto.Sessions
  alias Archeto.Sessions.Pair
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.StoryContext

  @doc """
  Whether `issue` should be offered *Pair on this ticket*: the predicate
  `Archeto.Sessions.Pair.open/2` enforces, so the button never appears where
  the server would refuse it. An epic also needs a `story_context` (bd-3u5jb2).
  """
  @spec eligible?(Issue.t() | nil) :: boolean()
  def eligible?(%Issue{issue_type: :epic} = epic),
    do: Pair.eligible?(epic) and StoryContext.of_epic(epic) != nil

  def eligible?(issue), do: Pair.eligible?(issue)

  @doc "Launch or reopen `issue`'s pair session, open it in the dock, and say which."
  @spec open(Phoenix.LiveView.Socket.t(), Issue.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket, %Issue{} = issue) do
    case Pair.open(issue) do
      {:ok, %{session: session, reopened?: reopened?}} ->
        _ = Sessions.request_open(session.id)
        put_flash(socket, :info, opened_message(reopened?))

      {:error, reason} ->
        put_flash(socket, :error, Pair.describe_error(reason))
    end
  end

  @doc "End `issue`'s pair session without Done, and say what was kept."
  @spec close(Phoenix.LiveView.Socket.t(), Issue.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket, %Issue{} = issue) do
    case Pair.close(issue) do
      {:ok, _ended} ->
        put_flash(
          socket,
          :info,
          "Ended the pair session. Its worktree and branch are kept for whoever picks the " <>
            "ticket up next."
        )

      {:error, reason} ->
        put_flash(socket, :error, Pair.describe_error(reason))
    end
  end

  @doc "Flash Done's outcome — `Archeto.Sessions.Pair.finish/2`'s result."
  @spec done_result(Phoenix.LiveView.Socket.t(), {:ok, map()} | {:error, term()}) ::
          Phoenix.LiveView.Socket.t()
  def done_result(socket, {:ok, %{route: :running}}),
    do: put_flash(socket, :info, "Done is still running; this page updates when it lands.")

  def done_result(socket, {:ok, %{route: :in_review}}),
    do:
      put_flash(
        socket,
        :info,
        "Done: the work is with the ReviewGate. On approval its PR opens, labelled " <>
          "pair-authored, and goes through CI and the merge queue."
      )

  def done_result(socket, {:ok, %{route: :pushed, sha: sha}}),
    do:
      put_flash(
        socket,
        :info,
        "Done: the session's commits were pushed to the story branch " <>
          "(#{String.slice(sha, 0, 12)}), and the session has ended."
      )

  def done_result(socket, {:ok, %{route: :no_changes}}),
    do:
      put_flash(
        socket,
        :info,
        "The session made no commits, so nothing was pushed. It has ended."
      )

  def done_result(socket, {:ok, _result}),
    do:
      put_flash(
        socket,
        :info,
        "Done: the PR is open, labelled pair-authored, and in the merge queue's hands."
      )

  def done_result(socket, {:error, reason}),
    do: put_flash(socket, :error, Pair.describe_error(reason))

  @doc "*Pair on this ticket*."
  attr :id, :string, required: true
  attr :rest, :global

  def pair_button(assigns) do
    ~H"""
    <ArchetoWeb.CoreComponents.Core.button
      id={@id}
      size="sm"
      variant="secondary"
      phx-click="pair"
      title="Open a hands-on agent session in this ticket's worktree, and work it together"
      {@rest}
    >
      <:icon><ArchetoWeb.CoreComponents.Core.icon name="hero-user-group-mini" /></:icon>
      Pair on this ticket
    </ArchetoWeb.CoreComponents.Core.button>
    """
  end

  @doc "*Done* — the pair session's finish. Disabled while one is running."
  attr :id, :string, required: true
  attr :finishing, :boolean, default: false
  attr :epic, :boolean, default: false, doc: "an epic pair session, whose Done pushes the story"

  attr :variant, :string,
    default: "primary",
    doc: "secondary where the region already has its primary (Backlog's Move to Ready)"

  attr :rest, :global

  def done_button(assigns) do
    ~H"""
    <ArchetoWeb.CoreComponents.Core.button
      id={@id}
      size="sm"
      variant={@variant}
      phx-click="pair_done"
      disabled={@finishing}
      title={done_title(@epic)}
      {@rest}
    >
      <:icon><ArchetoWeb.CoreComponents.Core.icon name="hero-check-circle-mini" /></:icon>
      {if @finishing, do: "Running Done…", else: "Done"}
    </ArchetoWeb.CoreComponents.Core.button>
    """
  end

  @doc "*End* — end the pair session without Done."
  attr :id, :string, required: true
  attr :rest, :global

  def end_button(assigns) do
    ~H"""
    <ArchetoWeb.CoreComponents.Core.button
      id={@id}
      size="sm"
      variant="secondary"
      phx-click="pair_end"
      data-confirm="End the pair session without Done? The worktree and branch are kept."
      title="End the session without Done; the worktree and branch are kept"
      {@rest}
    >
      <:icon><ArchetoWeb.CoreComponents.Core.icon name="hero-stop-circle-mini" /></:icon>
      End pairing
    </ArchetoWeb.CoreComponents.Core.button>
    """
  end

  defp done_title(true),
    do: "Push the session's commits to the story branch, without review or a PR"

  defp done_title(false),
    do: "Commit gate, then the PR (pair-authored), ReviewGate, CI and the merge queue"

  defp opened_message(true), do: "Reopened this ticket's pair session in the dock."

  defp opened_message(false),
    do: "Launched a pair session in this ticket's worktree — see the dock."
end
