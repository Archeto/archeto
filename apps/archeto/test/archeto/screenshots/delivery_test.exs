defmodule Archeto.Screenshots.DeliveryTest do
  use Archeto.DataCase, async: false

  import ExUnit.CaptureLog

  alias Archeto.Attachments
  alias Archeto.Attachments.Attachment
  alias Archeto.Repo
  alias Archeto.Screenshots.Config
  alias Archeto.Screenshots.Delivery
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Lifecycle.Attention, as: LifecycleAttention
  alias Archeto.Tasks.Workspace

  @moduletag :tmp_dir

  # A forge double: records what it was asked to host (and with which opts) and keeps the
  # description in an Agent. `hosting` is `:ok` or `{:error, reason}`.
  defmodule FakeForge do
    @moduledoc false
    def agent, do: :persistent_term.get({__MODULE__, :agent})

    def host_images(_ref, images, opts) do
      Agent.update(agent(), &Map.update!(&1, :hosted, fn h -> h ++ [{images, opts}] end))

      case Agent.get(agent(), & &1.hosting) do
        :ok ->
          {:ok, Map.new(images, fn i -> {i.name, {:ok, "https://img.test/" <> i.name}} end)}

        {:error, reason} ->
          {:error, reason}
      end
    end

    def get_description(_ref), do: {:ok, Agent.get(agent(), & &1.description)}

    def update_description(_ref, body) do
      Agent.update(agent(), &%{&1 | description: body})
      :ok
    end
  end

  # A forge whose call takes its process down (an exit, which no `rescue` sees).
  defmodule ExitingForge do
    @moduledoc false
    def host_images(_ref, _images, _opts), do: {:ok, %{}}
    def get_description(_ref), do: exit(:forge_gone)
    def update_description(_ref, _body), do: :ok
  end

  defp chunk(type, data), do: <<byte_size(data)::32, type::binary, data::binary, 0::32>>

  # A png that carries a metadata chunk (so the re-encode is observable); `salt` varies the bytes.
  defp png(salt, w \\ 4, h \\ 3) do
    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<w::32, h::32, 8, 6, 0, 0, 0>>) <>
      chunk("tEXt", "Comment\0SECRET-META") <>
      chunk("IDAT", "pixels-" <> salt) <> chunk("IEND", <<>>)
  end

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:archeto, :attachments)
    Application.put_env(:archeto, :attachments, root: Path.join(dir, "attachments"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:archeto, :attachments, previous),
        else: Application.delete_env(:archeto, :attachments)
    end)

    agent =
      start_supervised!(
        {Agent, fn -> %{description: "Worker summary", hosting: :ok, hosted: []} end}
      )

    :persistent_term.put({FakeForge, :agent}, agent)
    on_exit(fn -> :persistent_term.erase({FakeForge, :agent}) end)

    {:ok, ws} = Ash.create(Workspace, %{name: "dlv-ws", prefix: "dlv"})
    {:ok, issue} = Ash.create(Issue, %{title: "ui", workspace_id: ws.id, acceptance: "- ac"})

    issue =
      issue
      |> Ash.Changeset.for_update(:update, %{})
      |> Ash.Changeset.force_change_attribute(:state, :active)
      |> Ash.update!()

    {:ok, agent: agent, issue: issue, out: Path.join(dir, "out")}
  end

  # A capture result in `Capture.result/0`'s shape, with the image files on disk.
  defp result(issue, out, opts \\ []) do
    File.mkdir_p!(out)
    head = Keyword.get(opts, :head, "head1111111")
    scan = Keyword.get(opts, :scan, :clean)
    salt = Keyword.get(opts, :salt, "a")

    side = fn name, data ->
      file = Path.join(out, "#{head}-#{name}")
      File.write!(file, data)

      base = %{
        status: :ok,
        file: file,
        name: name,
        sha256: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower),
        bytes: byte_size(data)
      }

      if scan == :missing, do: base, else: Map.put(base, :scan, scan)
    end

    pair = fn id, before, after_ ->
      %{
        id: id,
        title: id,
        viewport: "desktop",
        theme: "light",
        label: "#{id} · desktop · light",
        kind: :changed,
        before: before,
        after: after_
      }
    end

    pairs = [
      pair.(
        "edit-modal",
        side.("edit-modal-desktop-light-before.png", png("b" <> salt)),
        side.("edit-modal-desktop-light-after.png", png("a" <> salt))
      ),
      pair.(
        "settings",
        %{status: :absent, reason: "new at this commit"},
        side.("settings-desktop-light-after.png", png("s" <> salt))
      )
    ]

    %{
      task_id: issue.id,
      base_sha: "base2222222",
      head_sha: head,
      pairs: pairs,
      boots: [],
      notes: nil,
      out_dir: out,
      manifest_path: Path.join(out, "capture.json")
    }
  end

  defp ctx(issue, extra \\ %{}) do
    Map.merge(%{task_id: issue.id, adapter: FakeForge, mr_ref: "#7", config: %Config{}}, extra)
  end

  defp hosted(agent), do: Agent.get(agent, & &1.hosted)
  defp description(agent), do: Agent.get(agent, & &1.description)
  defp attachments(issue), do: Attachments.list(issue.id)

  describe "a clean capture" do
    test "posts the pairs to the PR and attaches every image to the ticket", c do
      res = result(c.issue, c.out)

      assert {:ok, %{posted: 2, attached: 3, pruned: 0}} = Delivery.deliver(res, ctx(c.issue))

      # Poster.post ran with the capture's pairs: hosted images + a description table.
      assert [{images, opts}] = hosted(c.agent)
      assert length(images) == 3
      assert opts.task_id == c.issue.id
      assert opts.head_sha == "head1111111"
      assert opts.public_repo_ok == false

      d = description(c.agent)
      assert d =~ "Worker summary"
      assert d =~ "https://img.test/"
      assert d =~ "new at this commit"

      # create_capture ran per image, with provenance.
      rows = attachments(c.issue)
      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.source == "arbiter-capture"))
      assert Enum.all?(rows, &(&1.head_sha == "head1111111" and &1.base_sha == "base2222222"))
      assert rows |> Enum.map(& &1.role) |> Enum.sort() == ["after", "after", "before"]
      assert Enum.any?(rows, &(&1.shot_id == "settings" and &1.viewport == "desktop"))
    end

    test "what leaves is the re-encoded image, without its metadata", c do
      assert {:ok, _} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      [{images, _}] = hosted(c.agent)
      refute Enum.any?(images, &(&1.data =~ "SECRET-META"))
      assert Enum.all?(images, &(&1.data =~ "IDAT"))

      for row <- attachments(c.issue) do
        {:ok, blob} = Attachments.read_blob(row)
        refute blob =~ "SECRET-META"
      end
    end

    test "no PR yet: the ticket still gets its attachments and nothing is posted", c do
      assert {:ok, %{posted: nil, attached: 3}} =
               Delivery.deliver(result(c.issue, c.out), ctx(c.issue, %{mr_ref: nil}))

      assert hosted(c.agent) == []
      assert length(attachments(c.issue)) == 3
    end

    test "delivering the same head twice does not attach twice", c do
      res = result(c.issue, c.out)
      assert {:ok, %{attached: 3}} = Delivery.deliver(res, ctx(c.issue))
      assert {:ok, %{attached: 0}} = Delivery.deliver(res, ctx(c.issue))
      assert length(attachments(c.issue)) == 3
    end
  end

  describe "the data-safety scan gates every upload (fails closed)" do
    for {label, scan} <- [
          {"a capture with no scan result", :missing},
          {"an unknown scan result", :unknown},
          {"a failed scan", :failed},
          {"a withheld-looking scan", {:withheld, "email-domain"}}
        ] do
      test "#{label} uploads and attaches nothing", c do
        res = result(c.issue, c.out, scan: unquote(Macro.escape(scan)))

        assert {:error, {:scan_not_clean, _}} = Delivery.deliver(res, ctx(c.issue))

        assert hosted(c.agent) == []
        assert description(c.agent) == "Worker summary"
        assert attachments(c.issue) == []
      end
    end

    test "one unscanned image blocks the whole capture, clean siblings included", c do
      res = result(c.issue, c.out)
      [first, second] = res.pairs
      tainted = %{second | after: Map.delete(second.after, :scan)}

      assert {:error, {:scan_not_clean, _}} =
               Delivery.deliver(%{res | pairs: [first, tainted]}, ctx(c.issue))

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "an image that changed on disk after the scan is not published", c do
      res = result(c.issue, c.out)
      File.write!(hd(res.pairs).after.file, png("swapped-after-scan"))

      assert {:error, {:scan_not_clean, _}} = Delivery.deliver(res, ctx(c.issue))
      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end
  end

  describe "ingress checks per image" do
    test "an image that is not a png/webp/jpg is replaced by a text cell; the rest ships", c do
      res = result(c.issue, c.out)
      [first, second] = res.pairs
      File.write!(first.before.file, "<svg xmlns='http://www.w3.org/2000/svg'/>")
      sha = :crypto.hash(:sha256, File.read!(first.before.file)) |> Base.encode16(case: :lower)
      first = put_in(first.before.sha256, sha)

      assert {:ok, %{attached: 2}} =
               Delivery.deliver(%{res | pairs: [first, second]}, ctx(c.issue))

      assert description(c.agent) =~ "image rejected"
      assert [{images, _}] = hosted(c.agent)
      assert length(images) == 2
    end

    test "an over-dimension image is rejected before upload", c do
      res = result(c.issue, c.out)
      [first, second] = res.pairs
      big = png("big", 9000, 10)
      File.write!(first.after.file, big)
      sha = :crypto.hash(:sha256, big) |> Base.encode16(case: :lower)
      first = put_in(first.after.sha256, sha)

      assert {:ok, %{attached: 2}} =
               Delivery.deliver(%{res | pairs: [first, second]}, ctx(c.issue))

      assert description(c.agent) =~ "image rejected"
    end
  end

  describe "per-capture caps reject the capture whole" do
    test "more than max_images images", c do
      res = result(c.issue, c.out)
      config = %Config{limits: Map.put(%Config{}.limits, "max_images", 2)}

      assert {:error, {:capture_too_large, msg}} =
               Delivery.deliver(res, ctx(c.issue, %{config: config}))

      assert msg =~ "3 images"
      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
      # a UI change never ends in silence: the PR says why there are no images
      assert description(c.agent) =~ "capture over its limits"
    end

    test "more than max_capture_bytes bytes", c do
      res = result(c.issue, c.out)
      config = %Config{limits: Map.put(%Config{}.limits, "max_capture_bytes", 100)}

      assert {:error, {:capture_too_large, _}} =
               Delivery.deliver(res, ctx(c.issue, %{config: config}))

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "the defaults are 40 images and 24 MiB" do
      assert %Config{}.limits["max_images"] == 40
      assert %Config{}.limits["max_capture_bytes"] == 24 * 1024 * 1024
    end
  end

  describe "hosting gates" do
    test "public_repo_ok defaults to off and is passed to the forge as configured", c do
      assert {:ok, _} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))
      assert [{_, %{public_repo_ok: false}}] = hosted(c.agent)

      config = %Config{hosting: Map.put(%Config{}.hosting, "public_repo_ok", true)}

      assert {:ok, _} =
               Delivery.deliver(
                 result(c.issue, c.out, head: "head3333333", salt: "z"),
                 ctx(c.issue, %{config: config})
               )

      assert [_, {_, %{public_repo_ok: true}}] = hosted(c.agent)
    end

    test "a public (or unreadable) repo posts no image, raises public_repo_blocked, keeps the attachments",
         c do
      Agent.update(c.agent, &%{&1 | hosting: {:error, :public_repo_blocked}})

      assert {:ok, %{attached: 3}} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      d = description(c.agent)
      refute d =~ "https://img.test/"
      refute d =~ "<img"
      assert d =~ "public_repo_blocked"

      issue = Ash.get!(Issue, c.issue.id)
      assert issue.attention_cause == :screenshot_public_repo_blocked
      assert length(attachments(c.issue)) == 3
    end

    test "any other hosting failure raises hosting_blocked", c do
      Agent.update(c.agent, &%{&1 | hosting: {:error, "HTTP 403"}})

      assert {:ok, %{attached: 3}} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      assert Ash.get!(Issue, c.issue.id).attention_cause == :screenshot_hosting_blocked
    end

    test "a forge call that dies raises hosting_blocked and still attaches", c do
      assert {:ok, %{posted: nil, attached: 3}} =
               Delivery.deliver(result(c.issue, c.out), ctx(c.issue, %{adapter: ExitingForge}))

      assert Ash.get!(Issue, c.issue.id).attention_cause == :screenshot_hosting_blocked
    end

    test "an unreadable ticket attaches nothing and says so", c do
      context = ctx(c.issue, %{task_id: "dlv-gone", mr_ref: nil})

      assert {:ok, %{attached: 0, unpublished: unpublished}} =
               Delivery.deliver(result(c.issue, c.out), context)

      assert Enum.count(unpublished, &(&1 =~ "the ticket could not be read")) == 3
    end

    test "both causes are owned by the coordinator" do
      table = LifecycleAttention.table()

      for cause <- [:screenshot_hosting_blocked, :screenshot_public_repo_blocked] do
        assert Enum.any?(table, &(&1.cause == cause and &1.owner == :coordinator))
        assert cause in LifecycleAttention.causes()
      end
    end
  end

  describe "retention: the latest 2 head sets" do
    test "an older head's attachments are pruned (blob gone, row kept)", c do
      for {head, salt} <- [{"head-aaaa", "1"}, {"head-bbbb", "2"}, {"head-cccc", "3"}] do
        res = result(c.issue, c.out, head: head, salt: salt)
        assert {:ok, _} = Delivery.deliver(res, ctx(c.issue, %{mr_ref: nil}))
      end

      rows = Repo.all(Attachment)
      by_head = Enum.group_by(rows, & &1.head_sha)

      assert Enum.all?(by_head["head-aaaa"], &(&1.pruned_at != nil))
      assert Enum.all?(by_head["head-bbbb"], &is_nil(&1.pruned_at))
      assert Enum.all?(by_head["head-cccc"], &is_nil(&1.pruned_at))

      assert Enum.all?(by_head["head-aaaa"], &(Attachments.read_blob(&1) == {:error, :pruned}))
      assert Enum.all?(by_head["head-cccc"], &match?({:ok, _}, Attachments.read_blob(&1)))
    end

    test "hand-attached images are never pruned by the capture retention", c do
      {:ok, hand} =
        Attachments.create(c.issue, %{data: png("hand")}, source: "worker")

      for {head, salt} <- [{"h1", "1"}, {"h2", "2"}, {"h3", "3"}] do
        Delivery.deliver(
          result(c.issue, c.out, head: head, salt: salt),
          ctx(c.issue, %{mr_ref: nil})
        )
      end

      assert Repo.get!(Attachment, hand.id).pruned_at == nil
    end
  end

  describe "what was not published is said" do
    test "every side without an attachment is named, with why", c do
      res = result(c.issue, c.out)
      [edit, settings] = res.pairs
      edit = %{edit | before: %{status: :withheld, rule: "email-domain"}}
      res = %{res | pairs: [edit, settings]}

      assert {:ok, %{attached: 2, unpublished: unpublished}} =
               Delivery.deliver(res, ctx(c.issue))

      assert unpublished == [
               "edit-modal desktop light before: withheld by the data-safety scan: email-domain",
               "settings desktop light before: new at this commit"
             ]
    end

    test "an attachment the ticket refuses is named too", c do
      Application.put_env(:archeto, :attachments,
        root: Path.join(c.out, "a"),
        max_ticket_files: 1
      )

      assert {:ok, %{attached: 1, unpublished: unpublished}} =
               Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      assert Enum.count(unpublished, &(&1 =~ "could not be attached")) == 2
    end

    test "pairs of one shot at two viewports keep their own viewport and label", c do
      res = result(c.issue, c.out)
      [desktop, _] = res.pairs
      other = hd(result(c.issue, Path.join(c.out, "m"), salt: "mobile").pairs)
      mobile = %{other | viewport: "mobile", label: "edit-modal · mobile · light"}

      assert {:ok, %{attached: 4}} =
               Delivery.deliver(%{res | pairs: [desktop, mobile]}, ctx(c.issue))

      assert c.issue
             |> attachments()
             |> Enum.map(&{&1.viewport, &1.role, &1.caption})
             |> Enum.sort() == [
               {"desktop", "after", "edit-modal · desktop · light"},
               {"desktop", "before", "edit-modal · desktop · light"},
               {"mobile", "after", "edit-modal · mobile · light"},
               {"mobile", "before", "edit-modal · mobile · light"}
             ]
    end
  end

  # The production path: the gate's `plan/3` carries the delivery context, and `run/2` runs the
  # real `Capture.run/2` (stub booter and shooter, a real git repo) and then delivers.
  describe "wired into the review gate's capture step" do
    alias Archeto.Test.CaptureHostSandbox
    alias Archeto.Test.CaptureStubBooter
    alias Archeto.Test.CaptureStubShooter
    alias Archeto.Worker.ReviewGate.ScreenshotGate

    # The stub shooter, but the image it writes is a real png (with a metadata chunk).
    defmodule PngShooter do
      @moduledoc false
      @behaviour Archeto.Screenshots.Capture.Shooter

      @impl true
      def shoot(spec) do
        result = CaptureStubShooter.shoot(spec)
        if match?({:ok, _}, result) or result == :ok, do: File.write!(spec.out_file, png(spec))
        result
      end

      defp png(spec) do
        chunk = fn type, data -> <<byte_size(data)::32, type::binary, data::binary, 0::32>> end

        <<137, 80, 78, 71, 13, 10, 26, 10>> <>
          chunk.("IHDR", <<4::32, 3::32, 8, 6, 0, 0, 0>>) <>
          chunk.("tEXt", "Comment\0SECRET-META") <>
          chunk.("IDAT", "px-#{spec.role}-#{spec.path}") <> chunk.("IEND", <<>>)
      end
    end

    defp git!(dir, args) do
      {out, 0} = System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)
      String.trim(out)
    end

    setup %{tmp_dir: dir, issue: issue} do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(repo, "web"))
      git!(dir, ["init", "-q", "-b", "main", repo])
      git!(repo, ["config", "user.email", "t@example.com"])
      git!(repo, ["config", "user.name", "t"])
      File.write!(Path.join(repo, "web/page.txt"), "v1")
      git!(repo, ["add", "-A"])
      git!(repo, ["commit", "-q", "-m", "base"])
      base = git!(repo, ["rev-parse", "HEAD"])
      File.write!(Path.join(repo, "web/page.txt"), "v2")
      git!(repo, ["add", "-A"])
      git!(repo, ["commit", "-q", "-m", "head"])
      head = git!(repo, ["rev-parse", "HEAD"])

      File.mkdir_p!(Path.join(repo, ".arbiter"))

      File.write!(
        Path.join([repo, ".arbiter", "screenshots.json"]),
        Jason.encode!(%{"version" => 1, "shots" => [%{"id" => "home", "path" => "/"}]})
      )

      state = %{
        task_id: issue.id,
        repo: "trib/repo",
        worktree_path: repo,
        base_sha: base,
        head_sha: head,
        pr_ref: "#7",
        ci_adapter: FakeForge,
        screenshot_checked: nil,
        screenshot_plan_root: Path.join(dir, "plans")
      }

      workspace = %{
        config: %{
          "worker" => %{
            "repos" => %{
              "trib/repo" => %{
                "screenshots" => %{"ui_paths" => ["web/**"], "start_cmd" => "true"}
              }
            }
          }
        }
      }

      on_exit(fn ->
        File.rm_rf(Path.join(System.tmp_dir!(), "arbiter-review-screenshots/#{issue.id}"))
      end)

      {:ok, state: state, workspace: workspace, dom: ["Hello, fixture"]}
    end

    defp run_gate(state, workspace, ctx, shooter \\ PngShooter) do
      state =
        Map.put(state, :screenshot_opts,
          booter: CaptureStubBooter,
          shooter: shooter,
          sandbox: CaptureHostSandbox,
          ctx:
            Map.merge(
              %{test_pid: self(), routes: %{"before" => %{"/" => 200}, "after" => %{"/" => 200}}},
              ctx
            )
        )

      assert {:run, job} = ScreenshotGate.plan(state, workspace)
      ScreenshotGate.run(job)
    end

    # bd-2al7ft (post-merge failure): the adapters read their config from the process
    # dictionary, which the capture task never had, so a real MR got
    # `GitLab config missing "host"`. These run the real adapter against a workspace shaped like
    # the one that failed, with no `ci_adapter` override.
    @gitlab_merge %{
      "strategy" => "gitlab",
      "config" => %{
        "host" => "gitlab.com",
        "project_id" => 55_399_962,
        "credentials_ref" => "secret:gitlab_token"
      }
    }

    defp forge_workspace(merge, secrets) do
      n = System.unique_integer([:positive])

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "forge-ws-#{n}",
          prefix: "fw#{n}",
          config: %{
            "merge" => merge,
            "worker" => %{
              "repos" => %{
                "tonic" => %{
                  "screenshots" => %{"ui_paths" => ["web/**"], "start_cmd" => "true"}
                }
              }
            }
          },
          secrets: secrets
        })

      # Re-read, as the gate does: secrets come back as the stored ciphertext.
      Ash.get!(Workspace, ws.id)
    end

    defp run_forge_gate(c, workspace, pr_ref) do
      state = %{c.state | repo: "tonic", pr_ref: pr_ref} |> Map.delete(:ci_adapter)
      log = capture_log(fn -> send(self(), run_gate(state, workspace, %{dom_text: c.dom})) end)
      assert_received {:ok, %{pairs: [_]}}
      log
    end

    defp stub_gitlab(project) do
      test = self()
      base = "/api/v4/projects/#{project}"
      uploads = base <> "/uploads"
      mr = base <> "/merge_requests/598"

      Req.Test.stub(Archeto.Mergers.Gitlab.HTTP, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", ^base} ->
            Req.Test.json(conn, %{"visibility" => "private"})

          {"POST", ^uploads} ->
            send(test, {:upload, Plug.Conn.get_req_header(conn, "private-token")})

            conn
            |> Plug.Conn.put_status(201)
            |> Req.Test.json(%{"url" => "/uploads/s/#{System.unique_integer([:positive])}.png"})

          {"GET", ^mr} ->
            Req.Test.json(conn, %{"description" => "Worker summary"})

          {"PUT", ^mr} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test, {:description, Jason.decode!(body)["description"]})
            Req.Test.json(conn, %{})
        end
      end)
    end

    test "delivers to a GitLab MR with the workspace's merge config and secret", c do
      workspace = forge_workspace(@gitlab_merge, %{"gitlab_token" => "tok-ws"})
      stub_gitlab(55_399_962)

      log = run_forge_gate(c, workspace, "!598")

      refute log =~ "config missing"
      assert_received {:upload, ["tok-ws"]}
      assert_received {:upload, ["tok-ws"]}
      assert_received {:description, description}
      assert description =~ "/uploads/s/"
      assert length(attachments(c.issue)) == 2
    end

    test "a repo's own project_id override is the one delivered to", c do
      merge = put_in(@gitlab_merge, ["config", "repos"], %{"tonic" => %{"project_id" => 777}})
      workspace = forge_workspace(merge, %{"gitlab_token" => "tok-ws"})
      stub_gitlab(777)

      run_forge_gate(c, workspace, "!598")

      assert_received {:description, description}
      assert description =~ "/uploads/s/"
    end

    test "a merge.repos override that picks the forge for the repo is honoured", c do
      merge = %{"strategy" => "direct", "repos" => %{"tonic" => @gitlab_merge}}
      workspace = forge_workspace(merge, %{"gitlab_token" => "tok-ws"})
      stub_gitlab(55_399_962)

      run_forge_gate(c, workspace, "!598")

      assert_received {:description, description}
      assert description =~ "/uploads/s/"
    end

    test "delivers to a GitHub PR with the workspace's merge config", c do
      merge = %{
        "strategy" => "github",
        "config" => %{
          "owner" => "octo",
          "repo" => "widget",
          "credentials_ref" => "secret:github_token"
        }
      }

      workspace = forge_workspace(merge, %{"github_token" => "gh-ws"})
      test = self()

      Req.Test.stub(Archeto.Mergers.Github.HTTP, fn conn ->
        case {conn.method, conn.request_path} do
          # A public repo: nothing is uploaded, which is enough to prove the config was read.
          {"GET", "/repos/octo/widget"} ->
            Req.Test.json(conn, %{"private" => false, "visibility" => "public"})

          {"GET", "/repos/octo/widget/pulls/7"} ->
            Req.Test.json(conn, %{"body" => "Worker summary"})

          {"PATCH", "/repos/octo/widget/pulls/7"} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test, {:description, Jason.decode!(body)["body"]})
            Req.Test.json(conn, %{})
        end
      end)

      log = run_forge_gate(c, workspace, "#7")

      assert_received {:description, description}
      assert description =~ "public_repo_blocked"
      assert length(attachments(c.issue)) == 2
      refute log =~ "config missing"
    end

    test "a successful capture posts its pairs and attaches every image", c do
      assert {:ok, %{pairs: [_]}} = run_gate(c.state, c.workspace, %{dom_text: c.dom})

      # Poster.post ran: one table row on the PR description, hosted images in the forge.
      assert [{images, _}] = hosted(c.agent)
      assert length(images) == 2
      refute Enum.any?(images, &(&1.data =~ "SECRET-META"))
      assert description(c.agent) =~ "https://img.test/"

      # Attachments.create_capture ran once per image.
      rows = attachments(c.issue)
      assert length(rows) == 2

      assert Enum.all?(
               rows,
               &(&1.source == "arbiter-capture" and &1.head_sha == c.state.head_sha)
             )
    end

    test "a shooter that reports no page text is unscanned: nothing is uploaded or attached", c do
      assert {:ok, %{pairs: [pair]}} = run_gate(c.state, c.workspace, %{dom_text: :none})
      assert %{status: :withheld, rule: "scan-unavailable"} = pair.after

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "a page whose text trips the scan has that image withheld, never uploaded", c do
      dom = ["contact real.person@acme-corp.io"]
      assert {:ok, %{pairs: [pair]}} = run_gate(c.state, c.workspace, %{dom_text: dom})
      assert %{status: :withheld} = pair.after

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "a capture that failed delivers nothing and the outcome is unchanged", c do
      assert {:error, %{code: :route_error}} =
               run_gate(c.state, c.workspace, %{
                 routes: %{"before" => %{"/" => 200}, "after" => %{"/" => 500}}
               })

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "a delivery that raises does not change the capture outcome", c do
      state = %{c.state | ci_adapter: __MODULE__.Exploding}
      assert {:ok, %{pairs: [_]}} = run_gate(state, c.workspace, %{dom_text: c.dom})
    end

    defmodule Exploding do
      @moduledoc false
      def host_images(_ref, _images, _opts), do: raise("forge exploded")
      def get_description(_ref), do: raise("forge exploded")
      def update_description(_ref, _body), do: raise("forge exploded")
    end
  end
end
