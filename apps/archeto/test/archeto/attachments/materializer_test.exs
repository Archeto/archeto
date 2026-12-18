defmodule Archeto.Attachments.MaterializerTest do
  @moduledoc "Writing a ticket's attachments into a worker's worktree at dispatch (bd-0vq96f)."
  use Archeto.DataCase, async: false

  alias Archeto.AttachmentFixture, as: Fixture
  alias Archeto.Attachments
  alias Archeto.Attachments.Materializer
  alias Archeto.MCP.AgentConfig
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:archeto, :attachments)
    store = Path.join(dir, "store")
    Application.put_env(:archeto, :attachments, root: store)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:archeto, :attachments, previous),
        else: Application.delete_env(:archeto, :attachments)
    end)

    {:ok, ws} = Ash.create(Workspace, %{name: "mat-ws", prefix: "mat"})
    {:ok, issue} = Ash.create(Issue, %{title: "kit", workspace_id: ws.id, acceptance: "- ac"})

    worktree = Path.join(dir, "wt")
    File.mkdir_p!(worktree)
    {_, 0} = System.cmd("git", ["init", "-q", worktree])
    {:ok, issue: issue, worktree: worktree}
  end

  defp attach(issue, data, attrs) do
    {:ok, att} = Attachments.create(issue, Map.put(attrs, :data, data), source: "coordinator")
    att
  end

  test "writes each attachment under .arbiter/attachments at its relative path", ctx do
    %{issue: issue, worktree: wt} = ctx
    attach(issue, "wOF2" <> <<1, 2>>, %{path: "repo/fonts/Inter.woff2"})
    attach(issue, ~s({"a": 1}), %{path: "repo/tokens.json"})
    attach(issue, Fixture.png(4, 4), %{filename: "shot.png"})
    attach(issue, "plain", %{})

    assert {:ok, info} = Materializer.run(issue.id, wt)

    assert info.dir == ".arbiter/attachments"
    assert info.count == 4
    base = Path.join(wt, ".arbiter/attachments")
    assert File.read!(Path.join(base, "repo/fonts/Inter.woff2")) == "wOF2" <> <<1, 2>>
    assert File.read!(Path.join(base, "repo/tokens.json")) == ~s({"a": 1})
    assert File.read!(Path.join(base, "shot.png")) == Fixture.png(4, 4)
    assert Enum.any?(info.files, &(&1.path == "repo/tokens.json" and &1.byte_size == 8))
  end

  test "the directory is git-ignored once the worktree's .arbiter exclude is in place", ctx do
    %{issue: issue, worktree: wt} = ctx
    attach(issue, "x", %{path: "kit/a.txt"})
    :ok = AgentConfig.exclude_arbiter_dir(wt)
    assert {:ok, _} = Materializer.run(issue.id, wt)

    assert {_, 0} =
             System.cmd("git", ["-C", wt, "check-ignore", "-q", ".arbiter/attachments/kit/a.txt"])

    {status, 0} = System.cmd("git", ["-C", wt, "status", "--porcelain"])
    refute status =~ "attachments"
  end

  test "a re-run replaces what an earlier dispatch left", ctx do
    %{issue: issue, worktree: wt} = ctx
    attach(issue, "one", %{path: "a.txt"})
    stale = Path.join(wt, ".arbiter/attachments/stale.txt")
    File.mkdir_p!(Path.dirname(stale))
    File.write!(stale, "old")

    assert {:ok, %{count: 1}} = Materializer.run(issue.id, wt)
    refute File.exists?(stale)
  end

  test "a later attachment at the same path wins", %{issue: issue, worktree: wt} do
    attach(issue, "first", %{path: "same.txt"})
    attach(issue, "second", %{path: "same.txt"})
    assert {:ok, %{count: 1}} = Materializer.run(issue.id, wt)
    assert File.read!(Path.join(wt, ".arbiter/attachments/same.txt")) == "second"
  end

  test "pruned rows and tampered blobs are skipped and reported, not written", ctx do
    %{issue: issue, worktree: wt} = ctx
    good = attach(issue, "good", %{path: "good.txt"})
    bad = attach(issue, "bad", %{path: "bad.txt"})

    blob =
      Path.join([
        Attachments.root(),
        bad.workspace_id,
        String.slice(bad.sha256, 0, 2),
        "#{bad.sha256}.bin"
      ])

    File.write!(blob, "tampered")

    assert {:ok, info} = Materializer.run(issue.id, wt)
    assert info.count == 1
    assert [%{id: id, reason: :integrity}] = info.skipped
    assert id == bad.id
    assert File.exists?(Path.join(wt, ".arbiter/attachments/good.txt"))
    refute File.exists?(Path.join(wt, ".arbiter/attachments/bad.txt"))
    assert good.id != bad.id
  end

  test "a path that would leave the directory is never written", ctx do
    %{issue: issue, worktree: wt} = ctx
    att = attach(issue, "x", %{path: "ok/a.txt"})

    # Rows are validated on the way in; a row edited out of band is still held.
    {1, _} =
      Archeto.Repo.update_all(
        Ecto.Query.from(a in Attachments.Attachment, where: a.id == ^att.id),
        set: [path: "../../escape.txt"]
      )

    assert {:ok, %{count: 0, skipped: [%{reason: :unsafe_path}]}} = Materializer.run(issue.id, wt)
    refute File.exists?(Path.join(wt, ".arbiter/escape.txt"))
    refute File.exists?(Path.join(wt, "escape.txt"))
  end

  test "a ticket with no attachments writes nothing", %{issue: issue, worktree: wt} do
    assert {:ok, %{count: 0, files: []}} = Materializer.run(issue.id, wt)
    refute File.exists?(Path.join(wt, ".arbiter/attachments"))
  end

  describe "enabled?/1" do
    test "is off by default and per-dispatch or config can turn it on" do
      refute Materializer.enabled?([])
      assert Materializer.enabled?(materialize_attachments: true)
      refute Materializer.enabled?(materialize_attachments: false)

      Application.put_env(:archeto, :attachments, materialize: true)
      assert Materializer.enabled?([])
      refute Materializer.enabled?(materialize_attachments: false)
    end

    test "never for a run placed on a node: its checkout is not this worktree" do
      refute Materializer.enabled?(materialize_attachments: true, node: "n1")
    end
  end

  describe "context/3 (what the worker prompt is told)" do
    test "off: lists the attachments and points at ticket_attachment_get", ctx do
      %{issue: issue, worktree: wt} = ctx
      attach(issue, "x", %{path: "kit/a.txt"})

      assert %{count: 1, materialized_dir: nil, entries: [%{path: "kit/a.txt"}]} =
               Materializer.context(issue.id, wt, [])

      refute File.exists?(Path.join(wt, ".arbiter/attachments"))
    end

    test "on: materialises and reports the directory", ctx do
      %{issue: issue, worktree: wt} = ctx
      attach(issue, "x", %{path: "kit/a.txt"})

      assert %{count: 1, materialized_dir: ".arbiter/attachments"} =
               Materializer.context(issue.id, wt, materialize_attachments: true)

      assert File.exists?(Path.join(wt, ".arbiter/attachments/kit/a.txt"))
    end

    test "none: nil", %{issue: issue, worktree: wt} do
      assert Materializer.context(issue.id, wt, materialize_attachments: true) == nil
    end
  end
end
