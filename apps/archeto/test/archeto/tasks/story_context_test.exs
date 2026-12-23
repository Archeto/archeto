defmodule Archeto.Tasks.StoryContextTest do
  @moduledoc """
  bd-2jtoqw (A3): `issues.story_context` — validation, `bound_at`, and the
  inheritance a dispatch would mount (`docs/design/story-planning-support.md`
  §3).
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.StoryContext
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.GitFixture

  setup do
    %{clone: clone} = GitFixture.origin_and_clone(%{"plans/a.md" => "plan\n"})

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "sc-#{System.unique_integer([:positive])}",
        prefix: "sc",
        config: %{
          "repo_paths" => %{
            "app" => "/srv/nowhere/app",
            "specs" => clone,
            "integration" => %{"path" => "/srv/nowhere/i", "target_branch" => "develop"}
          },
          "default_repo" => "app"
        }
      })

    %{ws: ws, clone: clone}
  end

  defp issue!(ws, attrs \\ %{}) do
    Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))
  end

  defp context(overrides \\ %{}) do
    Map.merge(%{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}, overrides)
  end

  defp epic!(ws, context), do: issue!(ws, %{issue_type: :epic, story_context: context})

  defp parent!(parent, child) do
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: parent.id, to_issue_id: child.id})
  end

  defp create_error(ws, attrs) do
    assert {:error, error} =
             Ash.create(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))

    Exception.message(error)
  end

  describe "the attribute" do
    test "is nil by default", %{ws: ws} do
      issue = issue!(ws)
      assert issue.story_context == nil
      assert issue.story_context_due == nil
    end

    test "an epic takes it, with string keys and a server-written bound_at", %{ws: ws} do
      before = DateTime.utc_now()

      epic =
        epic!(ws, %{
          repo: "specs",
          ref: "origin/story/auth",
          path: "plans/auth/",
          bound_at: "1999"
        })

      assert %{
               "repo" => "specs",
               "ref" => "story/auth",
               "path" => "plans/auth",
               "bound_at" => bound_at
             } = epic.story_context

      {:ok, bound_at, 0} = DateTime.from_iso8601(bound_at)
      assert DateTime.compare(bound_at, before) in [:gt, :eq]
    end

    test "keeps bound_at when the folder changes, and writes a new one after removal",
         %{ws: ws} do
      epic = epic!(ws, context())
      first = epic.story_context["bound_at"]

      changed = Ash.update!(epic, %{story_context: context(%{"path" => "plans/other"})})
      assert changed.story_context["path"] == "plans/other"
      assert changed.story_context["bound_at"] == first

      removed = Ash.update!(changed, %{story_context: nil})
      assert removed.story_context == nil

      rebound = Ash.update!(removed, %{story_context: context()})
      refute rebound.story_context["bound_at"] == first
    end

    test "an empty map removes it", %{ws: ws} do
      epic = epic!(ws, context())
      assert Ash.update!(epic, %{story_context: %{}}).story_context == nil
    end

    test "is refused on anything but an epic", %{ws: ws} do
      assert create_error(ws, %{story_context: context()}) =~ "epic"

      task = issue!(ws)
      assert {:error, error} = Ash.update(task, %{story_context: context()})
      assert Exception.message(error) =~ "epic"
    end

    test "goes away when the epic is retyped", %{ws: ws} do
      epic = epic!(ws, context())
      retyped = Ash.update!(epic, %{issue_type: :feature})
      assert retyped.story_context == nil
    end

    test "refuses the repo's default branch", %{ws: ws, clone: clone} do
      default =
        GitFixture.git!(clone, ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])
        |> String.replace_prefix("origin/", "")

      for ref <- [default, "origin/" <> default, "refs/heads/" <> default] do
        assert create_error(ws, %{issue_type: :epic, story_context: context(%{"ref" => ref})}) =~
                 "default branch"
      end
    end

    test "refuses the configured integration branch, and main when nothing else is known",
         %{ws: ws} do
      assert create_error(ws, %{
               issue_type: :epic,
               story_context: context(%{"repo" => "integration", "ref" => "develop"})
             }) =~ "default branch"

      for ref <- ["main", "master"] do
        assert create_error(ws, %{
                 issue_type: :epic,
                 story_context: context(%{"repo" => "app", "ref" => ref})
               }) =~ "default branch"
      end
    end

    test "refuses a ref that is not a branch", %{ws: ws} do
      for bad <- ["HEAD", String.duplicate("a", 40), "refs/tags/v1", "-x", "a..b", "a b", ""] do
        assert {:error, _} =
                 Ash.create(Issue, %{
                   title: "t",
                   workspace_id: ws.id,
                   issue_type: :epic,
                   story_context: context(%{"ref" => bad})
                 }),
               "expected ref #{inspect(bad)} to be refused"
      end
    end

    test "refuses the repo root, CI directories and unsafe paths", %{ws: ws} do
      for bad <- [
            "",
            ".",
            "./",
            "/",
            "/etc",
            "../x",
            "plans/../..",
            ".github",
            ".github/workflows",
            ".GitHub/x",
            ".gitlab/ci",
            ".git",
            "plans/.git/x",
            "plans\u0000x",
            "plans\nx"
          ] do
        assert {:error, _} =
                 Ash.create(Issue, %{
                   title: "t",
                   workspace_id: ws.id,
                   issue_type: :epic,
                   story_context: context(%{"path" => bad})
                 }),
               "expected path #{inspect(bad)} to be refused"
      end
    end

    test "refuses a repo that is not a repo_paths key, and missing keys", %{ws: ws} do
      assert create_error(ws, %{issue_type: :epic, story_context: context(%{"repo" => "nope"})}) =~
               "nope"

      for bad <- [%{"repo" => "specs"}, %{"ref" => "x", "path" => "p"}, %{"repo" => 1}] do
        assert {:error, _} =
                 Ash.create(Issue, %{
                   title: "t",
                   workspace_id: ws.id,
                   issue_type: :epic,
                   story_context: bad
                 })
      end
    end
  end

  describe "effective/1" do
    test "a child inherits it from the nearest epic, at any depth", %{ws: ws} do
      outer = epic!(ws, context(%{"path" => "plans/outer"}))
      inner = epic!(ws, context(%{"path" => "plans/inner"}))
      middle = issue!(ws)
      child = issue!(ws)

      parent!(outer, inner)
      parent!(inner, middle)
      parent!(middle, child)

      assert {:ok, %{repo: "specs", ref: "story/auth", path: "plans/inner", epic_ids: [id]}} =
               StoryContext.effective(child)

      assert id == inner.id
    end

    test "is nil without an epic that has one", %{ws: ws} do
      epic = issue!(ws, %{issue_type: :epic})
      child = issue!(ws)
      parent!(epic, child)

      assert StoryContext.effective(child) == {:ok, nil}
      assert StoryContext.effective(issue!(ws)) == {:ok, nil}
    end

    test "an epic reads its own", %{ws: ws} do
      epic = epic!(ws, context())
      assert {:ok, %{path: "plans/auth"}} = StoryContext.effective(epic)
    end

    test "two equally near epics that agree are one", %{ws: ws} do
      a = epic!(ws, context())
      b = epic!(ws, context())
      child = issue!(ws)
      parent!(a, child)
      parent!(b, child)

      assert {:ok, %{epic_ids: ids}} = StoryContext.effective(child)
      assert Enum.sort(ids) == Enum.sort([a.id, b.id])
    end

    test "two equally near epics that disagree are ambiguous", %{ws: ws} do
      a = epic!(ws, context())
      b = epic!(ws, context(%{"path" => "plans/other"}))
      child = issue!(ws)
      parent!(a, child)
      parent!(b, child)

      assert {:error, {:ambiguous_story_context, ids}} = StoryContext.effective(child)
      assert ids == Enum.sort([a.id, b.id])

      assert %{effective_story_context: nil, story_context_error: message} =
               StoryContext.payload(child)

      assert message =~ a.id
    end
  end
end
