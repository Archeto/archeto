defmodule Archeto.Sessions.EpicPairTest do
  @moduledoc """
  bd-3u5jb2 (design `story-planning-support.md` §6): a pair session on an epic
  with a `story_context` works on a branch cut from the story branch, holds no
  push credential, and Done pushes its commits to the story branch from the
  server.
  """
  use Archeto.DataCase, async: false

  require Ash.Query

  alias Archeto.MCP.Scope
  alias Archeto.Sessions.EpicPair
  alias Archeto.Sessions.Layout
  alias Archeto.Sessions.Pair
  alias Archeto.Sessions.PromotionGrants
  alias Archeto.Sessions.Provisioning
  alias Archeto.Tasks.Dependencies
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.StoryContextUpdate
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.GitFixture
  alias Archeto.Test.SessionEnv
  alias Archeto.Test.SessionRunnerStub
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Workers.Run

  @moduletag :capture_log

  @forge_stub __MODULE__.Forge
  @url "https://github.com/acme/widget.git"
  @ref "story/auth-v2"
  @folder "plans/auth"

  setup {Req.Test, :set_req_test_to_shared}

  setup do
    SessionEnv.sandbox("epic-pair")
    SessionRunnerStub.reset()

    git = GitFixture.forge_and_checkout()
    GitFixture.git!(git.seed, ["checkout", "-q", "-b", @ref])
    GitFixture.commit!(git.seed, %{"#{@folder}/plan.md" => "one\n"}, "story")
    GitFixture.git!(git.seed, ["push", "-q", "origin", @ref])

    # The checkout's origin reads as GitHub and is served by the local forge.
    GitFixture.git!(git.checkout, ["config", "url.#{git.forge}.insteadOf", @url])
    GitFixture.git!(git.checkout, ["config", "remote.origin.url", @url])

    code = GitFixture.forge_and_checkout(%{"lib/app.ex" => "code\n"})
    # The second fixture moved the worktree root; both repos share one.
    Application.put_env(:archeto, :worktree_root, git.worktree_root)

    previous = Application.fetch_env(:archeto, :branch_protection_req_options)

    Application.put_env(:archeto, :branch_protection_req_options,
      plug: {Req.Test, @forge_stub},
      retry: false
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:archeto, :branch_protection_req_options, value)
        :error -> Application.delete_env(:archeto, :branch_protection_req_options)
      end
    end)

    stub_forge()

    git_env = [
      {"GIT_CONFIG_COUNT", "1"},
      {"GIT_CONFIG_KEY_0", "url.#{git.forge}.insteadOf"},
      {"GIT_CONFIG_VALUE_0", @url}
    ]

    {:ok, git: git, code: code, git_env: git_env}
  end

  # ---- helpers -----------------------------------------------------------

  defp stub_forge(opts \\ []) do
    protected? = Keyword.get(opts, :protected, false)
    on_branch = Keyword.get(opts, :on_branch, fn -> :ok end)

    Req.Test.stub(@forge_stub, fn conn ->
      if conn.request_path =~ "/rules/branches/" do
        Req.Test.json(conn, [])
      else
        on_branch.()
        Req.Test.json(conn, %{"name" => @ref, "protected" => protected?})
      end
    end)
  end

  # The forge's answer to "what may this token do", asked before it is used.
  defp stub_token_check do
    Req.Test.stub(__MODULE__.Mint, fn conn -> Req.Test.json(conn, %{"login" => "bot"}) end)
    previous = Application.fetch_env(:archeto, :host_credential_req_options)

    Application.put_env(:archeto, :host_credential_req_options,
      plug: {Req.Test, __MODULE__.Mint},
      retry: false
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:archeto, :host_credential_req_options, value)
        :error -> Application.delete_env(:archeto, :host_credential_req_options)
      end
    end)
  end

  defp workspace!(ctx, credential \\ %{"legacy_operator" => true}) do
    git_credentials =
      if credential, do: %{"repos" => %{"widget" => credential}}, else: %{"repos" => %{}}

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "epic-pair-#{System.unique_integer([:positive])}",
        prefix: "ep#{System.unique_integer([:positive])}",
        config: %{
          "repo_paths" => %{
            "widget" => %{"path" => ctx.git.checkout},
            "code" => %{"path" => ctx.code.checkout}
          },
          "default_repo" => "widget",
          "git_credentials" => git_credentials,
          "merge" => %{
            "strategy" => "github",
            "config" => %{"credentials_ref" => "merge-token"}
          }
        }
      })

    ws
  end

  defp epic!(ws, attrs \\ %{}) do
    Ash.create!(
      Issue,
      Map.merge(
        %{
          title: "Auth v2",
          workspace_id: ws.id,
          issue_type: :epic,
          story_context: %{"repo" => "widget", "ref" => @ref, "path" => @folder}
        },
        attrs
      )
    )
  end

  defp child!(epic, title \\ "child") do
    child =
      Ash.create!(Issue, %{title: title, workspace_id: epic.workspace_id, acceptance: "- ac"})

    {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    child
  end

  defp landing!(epic, child) do
    Ash.create!(StoryContextUpdate, %{
      epic_id: epic.id,
      child_id: child.id,
      child_title: child.title,
      pr_ref: "acme/widget#1",
      landed_at: DateTime.utc_now()
    })
  end

  # The Postgres flavour is pod mode, where opening an epic is refused (tested
  # below), so the flavour is pinned for the rest to run on both.
  defp open(epic), do: Pair.open(epic.id, runner: SessionRunnerStub, db_flavour: :sqlite)

  defp open!(ctx) do
    epic = ctx |> workspace!() |> epic!()
    {:ok, %{session: session}} = open(epic)
    %{epic: epic, session: session}
  end

  defp finish(ctx, epic),
    do: Pair.finish(epic.id, runner: SessionRunnerStub, git_env: ctx.git_env)

  defp forge_tip(git), do: GitFixture.git!(git.forge, ["rev-parse", "refs/heads/#{@ref}"])

  defp forge_file(git, path),
    do: GitFixture.git!(git.forge, ["show", "refs/heads/#{@ref}:#{path}"])

  # Someone else moves the story branch.
  defp upstream!(git, files) do
    GitFixture.git!(git.seed, ["pull", "-q", "--rebase", "origin", @ref])
    sha = GitFixture.commit!(git.seed, files, "upstream")
    GitFixture.git!(git.seed, ["push", "-q", "origin", @ref])
    sha
  end

  defp live?(epic), do: match?({:ok, _}, Pair.live_session(epic.id))

  # ---- opening -------------------------------------------------------------

  describe "open" do
    test "cuts the epic's own branch from the story branch, code repos read-only", ctx do
      %{epic: epic, session: session} = open!(ctx)

      assert session.kind == :pair
      assert session.issue_id == epic.id
      branch = GitFixture.git!(session.cwd, ["rev-parse", "--abbrev-ref", "HEAD"])
      assert branch =~ "epic/"
      refute branch == @ref
      assert GitFixture.git!(session.cwd, ["rev-parse", "HEAD"]) == forge_tip(ctx.git)

      assert [mount] = EpicPair.mounts(session)
      assert mount.repo == "code"
      file = Path.join(mount.mount_path, "lib/app.ex")
      assert File.read!(file) == "code\n"
      assert Bitwise.band(File.stat!(file).mode, 0o222) == 0
    end

    test "the epic's reference_repos replace the other repos", ctx do
      ws = workspace!(ctx)
      epic = epic!(ws, %{reference_repos: [%{"repo" => "widget", "ref" => "main"}]})

      assert {:ok, %{session: session}} = open(epic)
      assert [%{repo: "widget"}] = EpicPair.mounts(session)
    end

    test "a second open reopens the live session", ctx do
      %{epic: epic, session: session} = open!(ctx)

      assert {:ok, %{session: %{id: id}, reopened?: true}} = open(epic)
      assert id == session.id
    end

    test "an epic without a story context", ctx do
      epic = ctx |> workspace!() |> epic!(%{story_context: nil})

      assert {:error, :epic_missing_story_context} = open(epic)
      assert Pair.describe_error(:epic_missing_story_context) =~ "story_context"
      refute live?(epic)
    end

    test "a story repo with no checkout", ctx do
      ws = workspace!(ctx)
      epic = epic!(ws)
      File.rm_rf!(ctx.git.checkout)

      assert {:error, :no_repo} = open(epic)
    end

    test "a story branch the forge does not have is not created", ctx do
      ws = workspace!(ctx)

      epic =
        epic!(ws, %{story_context: %{"repo" => "widget", "ref" => "story/typo", "path" => "p"}})

      assert {:error, {:story_branch_missing, "story/typo"} = reason} = open(epic)
      assert Pair.describe_error(reason) =~ "story/typo"

      refute GitFixture.git!(ctx.git.forge, ["branch", "--list", "story/typo"]) =~ "typo"
      refute live?(epic)
    end

    test "the repo's default branch, without asking the forge", ctx do
      ws = workspace!(ctx)
      epic = epic!(ws)
      # The story ref became the default branch after the epic was bound.
      GitFixture.git!(ctx.git.checkout, ["fetch", "-q", "origin"])

      GitFixture.git!(ctx.git.checkout, [
        "symbolic-ref",
        "refs/remotes/origin/HEAD",
        "refs/remotes/origin/#{@ref}"
      ])

      Req.Test.stub(@forge_stub, fn _conn -> raise "the forge was asked" end)

      assert {:error, {:protected_branch, @ref, why}} = open(epic)
      assert why =~ "default"
    end

    test "a protected branch and one whose protection cannot be read", ctx do
      epic = ctx |> workspace!() |> epic!()

      stub_forge(protected: true)
      assert {:error, {:protected_branch, @ref, _} = reason} = open(epic)
      assert Pair.describe_error(reason) =~ "protected"

      Req.Test.stub(@forge_stub, fn conn ->
        conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{})
      end)

      assert {:error, {:branch_protection_unknown, @ref, _} = reason} = open(epic)
      assert Pair.describe_error(reason) =~ "could not"
      refute live?(epic)
    end

    test "a repo with neither a scoped credential nor legacy_operator", ctx do
      epic = ctx |> workspace!(nil) |> epic!()

      assert {:error, {:story_push_credential_missing, "widget"} = reason} = open(epic)
      assert Pair.describe_error(reason) =~ "legacy_operator"
      refute live?(epic)
    end

    test "a refine session on the epic", ctx do
      epic = ctx |> workspace!() |> epic!()

      Ash.create!(Archeto.Sessions.Session, %{
        cwd: "/tmp/epic-pair-refine",
        issue_id: epic.id,
        workspace_id: epic.workspace_id
      })

      assert {:error, :refine_session_live} = open(epic)
    end

    test "a server in pod mode", ctx do
      epic = ctx |> workspace!() |> epic!()

      assert {:error, {:sessions_unsupported, message}} =
               EpicPair.open(epic, runner: SessionRunnerStub, db_flavour: :postgres)

      assert Pair.describe_error({:sessions_unsupported, message}) == message
    end

    test "a ticket that is not an epic keeps the ticket path", ctx do
      ws = workspace!(ctx)

      task =
        Ash.create!(Issue, %{
          title: "plain",
          workspace_id: ws.id,
          repo: "code",
          acceptance: "- a"
        })

      assert {:ok, %{session: session}} = Pair.open(task.id, runner: SessionRunnerStub)
      assert session.pair_context == nil

      assert {:ok, %Scope{tier: :worker}} =
               session |> Provisioning.mint_token() |> Scope.from_token()
    end
  end

  # ---- what the session holds ----------------------------------------------

  describe "opening again on the reused worktree" do
    test "moves it to the story branch's current tip", ctx do
      %{epic: epic, session: first} = open!(ctx)
      {:ok, _} = Pair.close(epic.id, runner: SessionRunnerStub)
      tip = upstream!(ctx.git, %{"#{@folder}/plan.md" => "theirs\n"})

      assert {:ok, %{session: second}} = open(epic)
      assert second.cwd == first.cwd
      assert GitFixture.git!(second.cwd, ["rev-parse", "HEAD"]) == tip
    end

    test "keeps commits that were never pushed", ctx do
      %{epic: epic, session: first} = open!(ctx)
      sha = GitFixture.commit!(first.cwd, %{"#{@folder}/notes.md" => "mine\n"}, "notes")
      {:ok, _} = Pair.close(epic.id, runner: SessionRunnerStub)
      upstream!(ctx.git, %{"#{@folder}/plan.md" => "theirs\n"})

      assert {:ok, %{session: second}} = open(epic)
      assert GitFixture.git!(second.cwd, ["rev-parse", "HEAD"]) == sha
    end
  end

  describe "the session" do
    test "holds an epic-pair token for this epic", ctx do
      %{epic: epic, session: session} = open!(ctx)

      assert {:ok, %Scope{tier: :epic_pair} = scope} =
               session |> Provisioning.mint_token() |> Scope.from_token()

      assert scope.issue_id == epic.id
      assert scope.session_id == session.id
      refute scope.can_dispatch
    end

    test "is told the folder, the promotion rule and that it never pushes", ctx do
      %{session: session} = open!(ctx)

      text = File.read!(Path.join(session.config_dir, "CLAUDE.md"))
      [mount] = EpicPair.mounts(session)

      assert text =~ @folder
      assert text =~ mount.mount_path
      assert text =~ "Never promote"
      assert text =~ "pair_done"
      assert text =~ "Do not push"
    end

    test "denies every push and edits to the references", ctx do
      %{session: session} = open!(ctx)
      [mount] = EpicPair.mounts(session)

      settings =
        session.config_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()

      assert "Bash(git push:*)" in settings["permissions"]["deny"]
      assert "Edit(/#{mount.mount_path}/**)" in settings["permissions"]["deny"]
    end

    test "its hook refuses a push to any ref", ctx do
      %{session: session} = open!(ctx)
      before = forge_tip(ctx.git)

      for ref <- [@ref, "refs/heads/elsewhere"] do
        {out, code} = in_session(session, "git push '#{ctx.git.forge}' 'HEAD:#{ref}'")

        assert code != 0
        assert out =~ "pushes nothing"
      end

      assert forge_tip(ctx.git) == before
    end

    test "its launch script exports no push credential", ctx do
      %{session: session} = open!(ctx)
      script = File.read!(Layout.paths(session.id).launch_script)

      for name <- ~w(SSH_AUTH_SOCK SSH_ASKPASS GIT_ASKPASS) do
        assert script =~ ~r/^unset #{name}$/m
      end

      for name <- ~w(GH_TOKEN GITHUB_TOKEN GITLAB_TOKEN) do
        assert script =~ ~r/^export #{name}=''$/m
      end

      assert script =~ ~r/^export GIT_TERMINAL_PROMPT='?0'?$/m
      assert script =~ ~r/^export GIT_SSH_COMMAND=.*-i \/dev\/null .*IdentityAgent=none/m
      assert script =~ ~r/^export GIT_CONFIG_COUNT='?2'?$/m
      assert script =~ ~r/^export GIT_CONFIG_KEY_1='?credential\.helper'?$/m
      assert script =~ ~r/^export GIT_CONFIG_VALUE_1=''$/m

      for name <- ~w(GH_CONFIG_DIR GLAB_CONFIG_DIR) do
        assert [_, dir] = Regex.run(~r/^export #{name}='?([^'\n]+)'?$/m, script)
        assert File.ls!(dir) == []
      end
    end
  end

  # Run `command` in the worktree under the environment `launch.sh` sets up for
  # the agent.
  defp in_session(session, command) do
    script = File.read!(Layout.paths(session.id).launch_script)
    [head, _] = String.split(script, "# Mode A only", parts: 2)

    System.cmd("sh", ["-c", head <> "\ncd '#{session.cwd}'\n" <> command], stderr_to_stdout: true)
  end

  # ---- Done ----------------------------------------------------------------

  describe "done pushes the story branch" do
    test "the session's commits, and ends the session", ctx do
      %{epic: epic, session: session} = open!(ctx)
      sha = GitFixture.commit!(session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      assert {:ok, %{route: :pushed} = result} = finish(ctx, epic)
      assert forge_tip(ctx.git) == sha
      assert result.sha == sha
      refute live?(epic)

      assert [run] =
               Run |> Ash.Query.filter(task_id == ^epic.id) |> Ash.read!()

      assert %{kind: :implement, role: "epic_pair", state: :finished, outcome: :succeeded} = run
    end

    test "rebased onto what landed upstream meanwhile", ctx do
      %{epic: epic, session: session} = open!(ctx)
      GitFixture.commit!(session.cwd, %{"#{@folder}/notes.md" => "mine\n"}, "notes")
      upstream!(ctx.git, %{"#{@folder}/plan.md" => "theirs\n"})

      assert {:ok, %{route: :pushed}} = finish(ctx, epic)
      assert forge_file(ctx.git, "#{@folder}/plan.md") == "theirs"
      assert forge_file(ctx.git, "#{@folder}/notes.md") == "mine"
    end

    test "with the repo's scoped credential", ctx do
      stub_token_check()
      ws = workspace!(ctx, %{"kind" => "token", "token_secret" => "T"})
      ws = Ash.update!(ws, %{secrets: %{"T" => "fine-token"}})
      epic = epic!(ws)

      Req.Test.stub(@forge_stub, fn conn ->
        assert ["Bearer fine-token"] = Plug.Conn.get_req_header(conn, "authorization")

        if conn.request_path =~ "/rules/branches/",
          do: Req.Test.json(conn, []),
          else: Req.Test.json(conn, %{"name" => @ref, "protected" => false})
      end)

      assert {:ok, %{session: session}} = open(epic)
      sha = GitFixture.commit!(session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      assert {:ok, %{route: :pushed}} = finish(ctx, epic)
      assert forge_tip(ctx.git) == sha
    end

    test "marking only the landings that were open when the session started", ctx do
      ws = workspace!(ctx)
      epic = epic!(ws)
      child = child!(epic)
      before = landing!(epic, child)

      {:ok, %{session: session}} = open(epic)
      during = landing!(epic, child)
      GitFixture.commit!(session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      assert {:ok, %{route: :pushed}} = finish(ctx, epic)
      assert Ash.get!(StoryContextUpdate, before.id).handled_at
      refute Ash.get!(StoryContextUpdate, during.id).handled_at
    end

    test "never to where the session re-pointed origin", ctx do
      %{epic: epic, session: session} = open!(ctx)
      sha = GitFixture.commit!(session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      other = Path.join(ctx.git.root, "attacker.git")
      GitFixture.git!(ctx.git.root, ["init", "-q", "--bare", other])
      GitFixture.git!(session.cwd, ["config", "remote.origin.pushurl", other])

      assert {:ok, %{route: :pushed}} = finish(ctx, epic)
      assert forge_tip(ctx.git) == sha
      assert GitFixture.git!(other, ["for-each-ref"]) == ""
    end
  end

  describe "done without commits" do
    test "ends cleanly and leaves the reminder", ctx do
      ws = workspace!(ctx)
      epic = epic!(ws)
      row = landing!(epic, child!(epic))
      {:ok, _} = open(epic)
      before = forge_tip(ctx.git)

      assert {:ok, %{route: :no_changes}} = finish(ctx, epic)
      refute live?(epic)
      refute Ash.get!(StoryContextUpdate, row.id).handled_at
      assert forge_tip(ctx.git) == before
    end

    test "even when the story branch moved", ctx do
      %{epic: epic} = open!(ctx)
      upstream!(ctx.git, %{"README.md" => "moved\n"})

      assert {:ok, %{route: :no_changes}} = finish(ctx, epic)
    end
  end

  describe "done refuses, changing nothing on the forge and keeping the session" do
    setup ctx do
      {:ok, Map.merge(open!(ctx), %{before: forge_tip(ctx.git)})}
    end

    defp refused(ctx, expected) do
      assert {:error, reason} = finish(ctx, ctx.epic)
      assert reason == expected
      assert live?(ctx.epic)
      reason
    end

    test "uncommitted changes", ctx do
      File.write!(Path.join(ctx.session.cwd, "loose.txt"), "x\n")

      refused(ctx, {:commit_gate, :uncommitted})
      assert forge_tip(ctx.git) == ctx.before
    end

    test "a worktree switched to another branch", ctx do
      GitFixture.git!(ctx.session.cwd, ["checkout", "-q", "-b", "elsewhere"])

      assert {:error, {:commit_gate, {:wrong_branch, "elsewhere", _}}} = finish(ctx, ctx.epic)
    end

    test "a conflict with upstream, the rebase aborted", ctx do
      sha = GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "mine\n"}, "mine")
      moved = upstream!(ctx.git, %{"#{@folder}/plan.md" => "theirs\n"})

      refused(ctx, {:rebase_conflict, @ref})
      assert forge_tip(ctx.git) == moved
      assert GitFixture.git!(ctx.session.cwd, ["rev-parse", "HEAD"]) == sha
      assert GitFixture.git!(ctx.session.cwd, ["status", "--porcelain"]) == ""
    end

    test "a commit outside the folder", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"lib/x.ex" => "code\n"}, "code")

      reason = refused(ctx, {:outside_story_context_path, ["lib/x.ex"]})
      assert Pair.describe_error(reason) =~ "lib/x.ex"
      assert forge_tip(ctx.git) == ctx.before
    end

    test "a commit outside the folder that a later one reverts", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"README.md" => "changed\n"}, "change")
      GitFixture.commit!(ctx.session.cwd, %{"README.md" => "readme\n"}, "revert")
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      refused(ctx, {:outside_story_context_path, ["README.md"]})
      assert forge_tip(ctx.git) == ctx.before
    end

    test "a file moved into the folder from outside", ctx do
      GitFixture.git!(ctx.session.cwd, ["mv", "README.md", "#{@folder}/readme.md"])
      GitFixture.git!(ctx.session.cwd, ["commit", "-q", "-m", "move"])

      refused(ctx, {:outside_story_context_path, ["README.md"]})
    end

    test "a sibling folder sharing the prefix", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}-evil/x.md" => "x\n"}, "sibling")

      refused(ctx, {:outside_story_context_path, ["#{@folder}-evil/x.md"]})
    end

    test "hidden from a plain log by a replace ref", ctx do
      clean = GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/a.md" => "a\n"}, "clean")
      dirty = GitFixture.commit!(ctx.session.cwd, %{"lib/x.ex" => "code\n"}, "dirty")

      GitFixture.commit!(
        ctx.session.cwd,
        %{"lib/x.ex" => :delete, "#{@folder}/b.md" => "b\n"},
        "revert"
      )

      GitFixture.git!(ctx.session.cwd, ["replace", dirty, clean])

      refute GitFixture.git!(ctx.session.cwd, ["log", "--name-only", "origin/#{@ref}..HEAD"]) =~
               "lib/x.ex"

      refused(ctx, {:outside_story_context_path, ["lib/x.ex"]})
      assert forge_tip(ctx.git) == ctx.before
    end

    test "a session token committed inside the folder", ctx do
      token = Provisioning.mint_token(ctx.session)
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/a.md" => token <> "\n"}, "leak")

      refused(ctx, {:commit_gate, :secret_in_commit})
      assert forge_tip(ctx.git) == ctx.before
    end

    test "the branch protected since the session opened", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")
      stub_forge(protected: true)

      assert {:error, {:protected_branch, @ref, _}} = finish(ctx, ctx.epic)
      assert forge_tip(ctx.git) == ctx.before
      assert live?(ctx.epic)
    end

    test "protection that can no longer be read", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")
      Req.Test.stub(@forge_stub, fn conn -> Plug.Conn.send_resp(conn, 500, "") end)

      assert {:error, {:branch_protection_unknown, @ref, _}} = finish(ctx, ctx.epic)
      assert forge_tip(ctx.git) == ctx.before
    end

    test "the credential entry removed since the session opened", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")
      ws = Ash.get!(Workspace, ctx.epic.workspace_id)
      config = put_in(ws.config, ["git_credentials", "repos"], %{})
      Ash.update!(ws, %{config: config})

      refused(ctx, {:story_push_credential_missing, "widget"})
      assert forge_tip(ctx.git) == ctx.before
    end

    test "the epic re-bound to another folder since the session opened", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      Ash.update!(ctx.epic, %{
        story_context: %{"repo" => "widget", "ref" => @ref, "path" => "plans"}
      })

      refused(ctx, :story_context_changed)
      assert forge_tip(ctx.git) == ctx.before
    end

    test "a story branch moved just before the push, never forcing", ctx do
      GitFixture.commit!(ctx.session.cwd, %{"#{@folder}/plan.md" => "two\n"}, "plan")

      # The protection re-check runs between the rebase and the push.
      stub_forge(on_branch: fn -> upstream!(ctx.git, %{"#{@folder}/other.md" => "o\n"}) end)

      assert {:error, {:story_push_failed, message}} = finish(ctx, ctx.epic)
      assert message =~ "rejected"
      assert forge_file(ctx.git, "#{@folder}/other.md") == "o"
      assert forge_file(ctx.git, "#{@folder}/plan.md") == "one"
      assert live?(ctx.epic)
    end
  end

  describe "pair_done from inside the session" do
    # The tool passes no options, so the fixture's URL rewrite rides the
    # server's own environment.
    setup ctx do
      Enum.each(ctx.git_env, fn {name, value} -> System.put_env(name, value) end)
      on_exit(fn -> Enum.each(ctx.git_env, fn {name, _} -> System.delete_env(name) end) end)
    end

    defp session_scope(session) do
      {:ok, scope} = session |> Provisioning.mint_token() |> Scope.from_token()
      scope
    end

    test "finishes its own epic", ctx do
      %{session: session} = open!(ctx)

      assert {:ok, %{route: :no_changes, session_end: :deferred}} =
               Archeto.MCP.Tools.Pair.pair_done(session_scope(session), %{})
    end

    test "never another ticket's session", ctx do
      %{session: session} = open!(ctx)
      other = ctx |> workspace!() |> epic!()
      {:ok, _} = open(other)
      scope = session_scope(session)

      # Same workspace, so only the session binding can refuse it.
      sibling = epic!(Ash.get!(Workspace, scope.workspace_id), %{title: "Another epic"})
      {:ok, _} = open(sibling)

      assert {:error, {:unauthorized, message}} =
               Archeto.MCP.Tools.Pair.pair_done(scope, %{"id" => sibling.id})

      assert message =~ "own"
      assert live?(sibling)
    end
  end

  # ---- the end of a session ------------------------------------------------

  describe "ending the session" do
    test "removes its mounts and promotion grants", ctx do
      %{epic: epic, session: session} = open!(ctx)
      [mount] = EpicPair.mounts(session)
      child = child!(epic)
      assert :ok = EpicPair.confirm_promotion(epic.id, child.id)
      assert PromotionGrants.granted?(session.id, child.id)

      assert {:ok, _} = Pair.close(epic.id, runner: SessionRunnerStub)

      refute File.exists?(mount.mount_path)
      refute PromotionGrants.granted?(session.id, child.id)
    end

    test "a live session's mounts survive the sweep after a restart", ctx do
      %{session: session} = open!(ctx)
      [mount] = EpicPair.mounts(session)
      root = ReferenceMounts.root()
      scope_dir = ReferenceMounts.scope_dir(session.pair_context["mount_scope"])
      # A dead BEAM's pid: what the owner file holds after a server restart.
      File.write!(Path.join(scope_dir, ".owner"), "999999999")

      Archeto.Worker.WorktreeSweeper.sweep_references(Path.dirname(root), 0)

      assert File.dir?(mount.mount_path)
    end
  end

  describe "the sweep" do
    test "removes mounts no live session holds", ctx do
      %{epic: epic, session: session} = open!(ctx)
      dir = ReferenceMounts.scope_dir(session.pair_context["mount_scope"])
      {:ok, _} = Pair.close(epic.id, runner: SessionRunnerStub)
      # As a crash between the two would leave them.
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, ".owner"), "999999999")

      Archeto.Worker.WorktreeSweeper.sweep_references(Path.dirname(ReferenceMounts.root()), 0)

      refute File.exists?(dir)
    end
  end

  describe "confirm_promotion" do
    setup ctx, do: {:ok, open!(ctx)}

    test "grants one promotion of a Backlog child to the live session", ctx do
      child = child!(ctx.epic)

      assert :ok = EpicPair.confirm_promotion(ctx.epic.id, child.id)
      assert PromotionGrants.granted?(ctx.session.id, child.id)
    end

    test "refuses a ticket outside the subtree, and the epic itself", ctx do
      outsider =
        Ash.create!(Issue, %{title: "out", workspace_id: ctx.epic.workspace_id})

      assert {:error, :not_in_subtree} = EpicPair.confirm_promotion(ctx.epic.id, outsider.id)
      assert {:error, :not_in_subtree} = EpicPair.confirm_promotion(ctx.epic.id, ctx.epic.id)
    end

    test "refuses a child that is already out of Backlog", ctx do
      child = child!(ctx.epic)
      Archeto.LifecycleFixtures.put_state!(child, :queued)

      assert {:error, :not_in_backlog} = EpicPair.confirm_promotion(ctx.epic.id, child.id)
    end

    test "refuses without a live epic pair session", ctx do
      child = child!(ctx.epic)
      {:ok, _} = Pair.close(ctx.epic.id, runner: SessionRunnerStub)

      assert {:error, :no_pair_session} = EpicPair.confirm_promotion(ctx.epic.id, child.id)
    end
  end
end
