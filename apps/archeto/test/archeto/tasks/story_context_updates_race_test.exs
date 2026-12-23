defmodule Archeto.Tasks.StoryContextUpdatesRaceTest do
  @moduledoc """
  bd-2jtoqw: two children of one epic landing at the same moment, on two
  committing connections. Both landings are recorded and the epic's sentence
  counts both. SQLite has one writer, so its twin of this is in
  `Archeto.Tasks.StoryContextUpdatesTest`.
  """
  use ExUnit.Case, async: false

  @moduletag :postgres_flavour

  import Archeto.LifecycleFixtures

  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.StoryContextUpdates
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.Unboxed

  # Enough fresh epics that an unserialised write fails reliably.
  @rounds 15

  test "two children landing at once lose neither" do
    for round <- 1..@rounds do
      n = System.unique_integer([:positive])

      ws =
        Unboxed.run(fn ->
          Ash.create!(Workspace, %{
            name: "scur-#{round}-#{n}",
            prefix: "scur#{n}",
            config: %{"repo_paths" => %{"specs" => "/srv/nowhere/specs"}}
          })
        end)

      on_exit(fn -> Unboxed.purge_workspace!(ws.id) end)

      {epic, [a, b]} = Unboxed.run(fn -> story!(ws) end)

      Unboxed.race([
        fn -> Ash.update!(a, %{}, action: :close) end,
        fn -> Ash.update!(b, %{}, action: :close) end
      ])

      {rows, due} =
        Unboxed.run(fn ->
          epic = Ash.get!(Issue, epic.id)
          {StoryContextUpdates.open_rows(epic), epic.story_context_due}
        end)

      assert Enum.sort(Enum.map(rows, & &1.child_id)) == Enum.sort([a.id, b.id])
      assert due =~ "2 children landed"
    end
  end

  # An epic with a story folder and two active children.
  defp story!(ws) do
    epic =
      Ash.create!(Issue, %{
        title: "story",
        issue_type: :epic,
        workspace_id: ws.id,
        story_context: %{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}
      })

    children =
      for title <- ~w(a b) do
        child = Ash.create!(Issue, %{title: title, workspace_id: ws.id})

        Ash.create!(Dependency, %{
          type: :parent_of,
          from_issue_id: epic.id,
          to_issue_id: child.id
        })

        put_state!(child, :active)
      end

    {epic, children}
  end
end
