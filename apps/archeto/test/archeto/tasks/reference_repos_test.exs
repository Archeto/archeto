defmodule Archeto.Tasks.ReferenceReposTest do
  @moduledoc """
  bd-6hu632 (A1): `issues.reference_repos` — validation and the inheritance a
  dispatch would mount.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.ReferenceRepos
  alias Archeto.Tasks.Workspace

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rr-#{System.unique_integer([:positive])}",
        prefix: "rr",
        config: %{
          "repo_paths" => %{"app" => "/srv/app", "specs" => "/srv/specs", "client" => "/srv/c"},
          "default_repo" => "app"
        }
      })

    %{ws: ws}
  end

  defp issue!(ws, attrs \\ %{}) do
    Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))
  end

  defp epic!(ws, refs), do: issue!(ws, %{issue_type: :epic, reference_repos: refs})

  defp parent!(parent, child) do
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: parent.id, to_issue_id: child.id})
  end

  defp ref(repo, ref), do: %{"repo" => repo, "ref" => ref}

  describe "the attribute" do
    test "defaults to an empty list", %{ws: ws} do
      assert issue!(ws).reference_repos == []
    end

    test "is normalised to string keys, on create and on update", %{ws: ws} do
      issue = issue!(ws, %{reference_repos: [%{repo: "specs", ref: "main"}]})
      assert issue.reference_repos == [ref("specs", "main")]

      updated = Ash.update!(issue, %{reference_repos: [ref("client", "v1.0")]})
      assert updated.reference_repos == [ref("client", "v1.0")]
      assert Ash.update!(updated, %{reference_repos: []}).reference_repos == []
    end

    test "keeps two refs of one repo and drops exact duplicates", %{ws: ws} do
      issue =
        issue!(ws, %{
          reference_repos: [ref("specs", "main"), ref("specs", "v1"), ref("specs", "main")]
        })

      assert issue.reference_repos == [ref("specs", "main"), ref("specs", "v1")]
    end

    test "refuses a repo that is not a repo_paths key", %{ws: ws} do
      assert {:error, error} =
               Ash.create(Issue, %{
                 title: "t",
                 workspace_id: ws.id,
                 reference_repos: [ref("nope", "main")]
               })

      assert Exception.message(error) =~ "nope"
    end

    test "refuses a ref that is not a valid git ref", %{ws: ws} do
      for bad <- ["-x", "a..b", "a b", "a\nb", "", "a~1", "a^", "a:b", "x.lock", "/a", "a/"] do
        assert {:error, _} =
                 Ash.create(Issue, %{
                   title: "t",
                   workspace_id: ws.id,
                   reference_repos: [ref("specs", bad)]
                 }),
               "expected #{inspect(bad)} to be refused"
      end
    end

    test "refuses an entry without repo or ref", %{ws: ws} do
      for bad <- [%{"repo" => "specs"}, %{"ref" => "main"}, %{"repo" => 1, "ref" => "main"}] do
        assert {:error, _} =
                 Ash.create(Issue, %{title: "t", workspace_id: ws.id, reference_repos: [bad]})
      end
    end
  end

  describe "effective/1" do
    test "is the ticket's own entries when it has no epic", %{ws: ws} do
      issue = issue!(ws, %{reference_repos: [ref("specs", "main")]})

      assert {:ok, [%{repo: "specs", ref: "main", source: :ticket}]} =
               ReferenceRepos.effective(issue)
    end

    test "is empty for a ticket without references", %{ws: ws} do
      assert ReferenceRepos.effective(issue!(ws)) == {:ok, []}
    end

    test "inherits from epics, nearest first, and the ticket's own entry wins", %{ws: ws} do
      top = epic!(ws, [ref("client", "main"), ref("specs", "old")])
      sub = epic!(ws, [ref("specs", "story")])
      child = issue!(ws, %{reference_repos: [ref("app", "v1")]})
      parent!(top, sub)
      parent!(sub, child)

      assert {:ok, entries} = ReferenceRepos.effective(child)

      assert Enum.map(entries, &{&1.repo, &1.ref, &1.source}) == [
               {"app", "v1", :ticket},
               {"specs", "story", :epic},
               {"client", "main", :epic}
             ]

      own = Ash.update!(child, %{reference_repos: [ref("specs", "mine")]})

      assert {:ok, entries} = ReferenceRepos.effective(own)
      assert Enum.map(entries, &{&1.repo, &1.ref}) == [{"specs", "mine"}, {"client", "main"}]
    end

    test "walks through non-epic parents and ignores their entries", %{ws: ws} do
      epic = epic!(ws, [ref("specs", "main")])
      mid = issue!(ws, %{reference_repos: [ref("client", "main")]})
      leaf = issue!(ws)
      parent!(epic, mid)
      parent!(mid, leaf)

      assert {:ok, [%{repo: "specs", ref: "main", epic_id: epic_id}]} =
               ReferenceRepos.effective(leaf)

      assert epic_id == epic.id
    end

    test "refuses two equally near epics that disagree", %{ws: ws} do
      a = epic!(ws, [ref("specs", "a")])
      b = epic!(ws, [ref("specs", "b")])
      child = issue!(ws)
      parent!(a, child)
      parent!(b, child)

      assert {:error, {:ambiguous_reference, "specs", ids}} = ReferenceRepos.effective(child)
      assert Enum.sort(ids) == Enum.sort([a.id, b.id])
    end

    test "two equally near epics that agree are one entry", %{ws: ws} do
      a = epic!(ws, [ref("specs", "main")])
      b = epic!(ws, [ref("specs", "main")])
      child = issue!(ws)
      parent!(a, child)
      parent!(b, child)

      assert {:ok, [%{repo: "specs", ref: "main"}]} = ReferenceRepos.effective(child)
    end

    test "a ticket entry settles a disagreement between its epics", %{ws: ws} do
      a = epic!(ws, [ref("specs", "a")])
      b = epic!(ws, [ref("specs", "b")])
      child = issue!(ws, %{reference_repos: [ref("specs", "c")]})
      parent!(a, child)
      parent!(b, child)

      assert {:ok, [%{ref: "c", source: :ticket}]} = ReferenceRepos.effective(child)
    end
  end

  describe "ancestors/1" do
    test "visits each ticket once, nearest first", %{ws: ws} do
      top = epic!(ws, [])
      a = epic!(ws, [])
      b = epic!(ws, [])
      child = issue!(ws)
      parent!(top, a)
      parent!(top, b)
      parent!(a, child)
      parent!(b, child)

      levels = Enum.map(ReferenceRepos.ancestors(child), fn {d, i} -> {d, i.id} end)

      assert Enum.sort(levels) == Enum.sort([{1, a.id}, {1, b.id}, {2, top.id}])
      assert List.last(levels) == {2, top.id}
    end
  end
end
