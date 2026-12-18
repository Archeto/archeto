defmodule Archeto.Worker.DispatchAttachmentsTest do
  @moduledoc """
  bd-0vq96f: with the opt-in on, a dispatch writes the ticket's attachments under the
  worktree's git-ignored `.arbiter/attachments/` and the worker prompt says where.
  Driven through the real `Dispatch.dispatch/2`.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Attachments
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Test.{ProcessCleanup, ResumeSlotFixture, StubMerger}
  alias Archeto.Worker.Dispatch

  @repo ResumeSlotFixture.repo()
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    ResumeSlotFixture.setup_repo!()
    StubMerger.reset()

    previous = Application.get_env(:archeto, :attachments)
    Application.put_env(:archeto, :attachments, root: Path.join(dir, "store"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:archeto, :attachments, previous),
        else: Application.delete_env(:archeto, :attachments)
    end)

    n = System.unique_integer([:positive])
    {:ok, ws} = Ash.create(Workspace, %{name: "da-#{n}", prefix: "da#{n}"})
    {:ok, task} = Ash.create(Issue, %{title: "reskin", workspace_id: ws.id})

    for {path, data} <- [
          {"kit/fonts/Inter.woff2", "wOF2" <> <<1, 2, 3>>},
          {"kit/favicon.ico", <<0, 0, 1, 0, 1, 0>>},
          {"kit/tokens.json", ~s({"c": "#b87333"})}
        ] do
      {:ok, _} = Attachments.create(task, %{data: data, path: path}, source: "coordinator")
    end

    {:ok, task: task}
  end

  defp dispatch(task, extra) do
    test = self()

    opts =
      [
        force: true,
        repo: @repo,
        start_driver: false,
        start_claude: true,
        claude_start: fn session_opts ->
          send(test, {:spawned, session_opts})
          {:ok, :captured}
        end
      ] ++ extra

    assert {:ok, %{worker_pid: pid, worktree_path: wt}} = Dispatch.dispatch(task.id, opts)
    on_exit(fn -> ProcessCleanup.stop(pid) end)
    assert_receive {:spawned, session_opts}
    {wt, Keyword.fetch!(session_opts, :prompt)}
  end

  test "opt-in: files land under .arbiter/attachments, git-ignored, and the prompt says so",
       ctx do
    {wt, prompt} = dispatch(ctx.task, materialize_attachments: true)

    base = Path.join(wt, ".arbiter/attachments")
    assert File.read!(Path.join(base, "kit/fonts/Inter.woff2")) == "wOF2" <> <<1, 2, 3>>
    assert File.read!(Path.join(base, "kit/tokens.json")) == ~s({"c": "#b87333"})
    assert File.exists?(Path.join(base, "kit/favicon.ico"))

    assert {_, 0} =
             System.cmd("git", ["check-ignore", "-q", ".arbiter/attachments/kit/tokens.json"],
               cd: wt
             )

    {status, 0} = System.cmd("git", ["status", "--porcelain"], cd: wt)
    refute status =~ "attachments"

    assert prompt =~ "TICKET ATTACHMENTS"
    assert prompt =~ ".arbiter/attachments/kit/fonts/Inter.woff2"
    assert prompt =~ "ticket_attachment_get"
  end

  test "default: nothing is written, but the prompt lists the files and the MCP read path",
       ctx do
    {wt, prompt} = dispatch(ctx.task, [])

    refute File.exists?(Path.join(wt, ".arbiter/attachments"))
    assert prompt =~ "TICKET ATTACHMENTS"
    assert prompt =~ "kit/fonts/Inter.woff2"
    assert prompt =~ "ticket_attachment_get"
    refute prompt =~ ".arbiter/attachments/kit"
  end
end
