defmodule Archeto.Workflows.CodeReview.ChecksTest do
  @moduledoc """
  Prompt persistence coverage for bd-9rdwe4 (#1017 gap G5): external reviews
  and ReviewPatrol re-reviews share this module's default invoker, and
  neither spawns through `Archeto.Worker` — so they need their own choke
  point for "persist what the agent was told, redacted".
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.Workspace
  alias Archeto.Workflows.CodeReview.Checks
  alias Archeto.Worker.PromptLog
  alias Archeto.Reviews.Transcript

  @diff """
  diff --git a/lib/foo.ex b/lib/foo.ex
  index abc..def 100644
  --- a/lib/foo.ex
  +++ b/lib/foo.ex
  @@ -1 +1 @@
  -old
  +new
  """

  setup do
    Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
      {:ok, ~s({"findings": []})}
    end)

    on_exit(fn -> Application.delete_env(:archeto, :code_review_invoker) end)

    root =
      Path.join(System.tmp_dir!(), "checks-prompt-test-#{System.unique_integer([:positive])}")

    prev = Application.get_env(:archeto, :output_log_root)
    Application.put_env(:archeto, :output_log_root, root)

    on_exit(fn ->
      File.rm_rf(root)

      if prev,
        do: Application.put_env(:archeto, :output_log_root, prev),
        else: Application.delete_env(:archeto, :output_log_root)
    end)

    :ok
  end

  test "persists the composed prompt, redacted, keyed by state[:review_record_id]" do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "checks-prompt-ws-#{System.unique_integer([:positive])}",
        worker_env: %{
          "MCP_SCOPE_TOKEN" => %{"value" => "tok_reviewsecret", "secret" => true}
        }
      })

    record_id = "review-record-#{System.unique_integer([:positive])}"

    state = %{
      review_record_id: record_id,
      workspace: ws,
      task: %{id: "bd-1", title: "reviewed task, token tok_reviewsecret"}
    }

    assert {:ok, []} = Checks.run(@diff, state)

    assert {:ok, persisted} = PromptLog.read(record_id)
    refute persisted =~ "tok_reviewsecret"
    assert persisted =~ "[REDACTED]"
    assert persisted =~ "BEGIN DIFF"
  end

  test "does nothing when state carries no review_record_id (unchanged behavior)" do
    state = %{}
    assert {:ok, []} = Checks.run(@diff, state)
  end

  describe "hedged findings (bd-a16rgk)" do
    test "a hedged ERROR finding is capped at INFO severity" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": [
           {"severity": "error", "file": "lib/foo.ex", "line": 1,
            "message": "unless the FallbackController has an :unauthorized clause this raises"}
         ]})}
      end)

      assert {:ok, [finding]} = Checks.run(@diff, %{})
      assert finding.severity == :info
      assert finding.message =~ "unless"
    end

    test "an un-hedged ERROR finding stays ERROR" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": [
           {"severity": "error", "file": "lib/foo.ex", "line": 1,
            "message": "calls Foo.bar/0 which was removed in this diff"}
         ]})}
      end)

      assert {:ok, [finding]} = Checks.run(@diff, %{})
      assert finding.severity == :error
    end

    test "a hedged WARNING finding stays WARNING (only blocking ERROR is capped)" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": [
           {"severity": "warning", "file": "lib/foo.ex", "line": 1,
            "message": "verify that this handles the nil case"}
         ]})}
      end)

      assert {:ok, [finding]} = Checks.run(@diff, %{})
      assert finding.severity == :warning
    end
  end

  describe "CI-contradicted findings (bd-a16rgk)" do
    test "an ERROR predicting a broad test failure is capped at INFO when CI is green" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": [
           {"severity": "error", "file": "lib/foo.ex", "line": 1,
            "message": "every bearer-authenticated test 401s because the key isn't base64url"}
         ]})}
      end)

      assert {:ok, [finding]} = Checks.run(@diff, %{pr: %{pipeline: :success}})
      assert finding.severity == :info
    end

    test "the same broad-failure ERROR stays ERROR when CI is not green" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": [
           {"severity": "error", "file": "lib/foo.ex", "line": 1,
            "message": "every bearer-authenticated test 401s because the key isn't base64url"}
         ]})}
      end)

      assert {:ok, [finding]} = Checks.run(@diff, %{pr: %{pipeline: :failed}})
      assert finding.severity == :error
    end

    test "an unrelated ERROR is unaffected by green CI" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": [
           {"severity": "error", "file": "lib/foo.ex", "line": 1,
            "message": "calls Foo.bar/0 which was removed in this diff"}
         ]})}
      end)

      assert {:ok, [finding]} = Checks.run(@diff, %{pr: %{pipeline: :success}})
      assert finding.severity == :error
    end

    test "prompt surfaces green CI status so the reviewer sees it up front" do
      Application.put_env(:archeto, :code_review_invoker, fn prompt, _state ->
        send(self(), {:prompt, prompt})
        {:ok, ~s({"findings": []})}
      end)

      assert {:ok, []} = Checks.run(@diff, %{pr: %{pipeline: :success}})
      assert_received {:prompt, prompt}
      assert prompt =~ "CI is GREEN"
    end
  end

  describe "GitHub file-fetch verification of out-of-diff ERROR findings (bd-a16rgk)" do
    defmodule StubAdapter do
      @moduledoc false
      def file_content(_mr_ref, "lib/fallback_controller.ex", "deadbeef") do
        {:ok, "def call(conn, {:error, :unauthorized}), do: ..."}
      end

      def file_content(_mr_ref, _path, _sha), do: {:error, :not_found}
    end

    setup do
      pending = fn ->
        Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
          {:ok, ~s({"findings": []})}
        end)
      end

      on_exit(pending)
      :ok
    end

    defp findings_response(message) do
      ~s({"findings": [
        {"severity": "error", "file": "lib/foo.ex", "line": 1,
         "message": #{Jason.encode!(message)}}
      ]})
    end

    test "a confident out-of-diff ERROR is downgraded to INFO when the fetched file refutes it" do
      calls = :counters.new(1, [])

      Application.put_env(:archeto, :code_review_invoker, fn prompt, _state ->
        n = :counters.get(calls, 1)
        :counters.add(calls, 1, 1)

        if n == 0 do
          {:ok,
           findings_response(
             "calls lib/fallback_controller.ex which raises for every unauthorized request"
           )}
        else
          assert prompt =~ "def call(conn, {:error, :unauthorized})"
          {:ok, ~s({"refuted": true})}
        end
      end)

      state = %{adapter: StubAdapter, mr_ref: "octo/widget#42", pr: %{head_sha: "deadbeef"}}

      assert {:ok, [finding]} = Checks.run(@diff, state)
      assert finding.severity == :info
    end

    test "stays ERROR when the fetched file confirms the finding" do
      Application.put_env(:archeto, :code_review_invoker, fn prompt, _state ->
        if prompt =~ "BEGIN FILE" do
          {:ok, ~s({"refuted": false})}
        else
          {:ok,
           findings_response(
             "calls lib/fallback_controller.ex which raises for every unauthorized request"
           )}
        end
      end)

      state = %{adapter: StubAdapter, mr_ref: "octo/widget#42", pr: %{head_sha: "deadbeef"}}

      assert {:ok, [finding]} = Checks.run(@diff, state)
      assert finding.severity == :error
    end

    test "stays ERROR (no crash) when the adapter has no file_content/3 capability" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        findings_response("calls lib/fallback_controller.ex which raises")
        |> then(&{:ok, &1})
      end)

      state = %{
        adapter: Archeto.Mergers.Direct,
        mr_ref: "octo/widget#42",
        pr: %{head_sha: "deadbeef"}
      }

      assert {:ok, [finding]} = Checks.run(@diff, state)
      assert finding.severity == :error
    end

    test "skips verification (stays ERROR) when a Tier-2 checkout (review_cwd) is already present" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        findings_response("calls lib/fallback_controller.ex which raises")
        |> then(&{:ok, &1})
      end)

      state = %{
        adapter: StubAdapter,
        mr_ref: "octo/widget#42",
        pr: %{head_sha: "deadbeef"},
        review_cwd: "/tmp/some-checkout"
      }

      assert {:ok, [finding]} = Checks.run(@diff, state)
      assert finding.severity == :error
    end
  end

  describe "transcript persistence (bd-7efini)" do
    @stream_json Enum.join(
                   [
                     ~s({"type":"system","subtype":"init","model":"claude-opus-5","session_id":"sess-9"}),
                     ~s({"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Grep","input":{"pattern":"tok_reviewsecret"}}]}}),
                     ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"one hit"}]}}),
                     ~s({"type":"result","subtype":"success","result":"{\\"findings\\": []}"})
                   ],
                   "\n"
                 )

    test "persists the reviewer's raw stream-json transcript, keyed by review_record_id" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": []}), %{model: "claude-opus-5"}, @stream_json}
      end)

      record_id = "review-record-#{System.unique_integer([:positive])}"

      assert {:ok, [], %{model: "claude-opus-5"}} =
               Checks.run(@diff, %{review_record_id: record_id})

      assert Transcript.exists?(record_id)
      assert %{line_count: 4, tool_use_count: 1} = Transcript.summary(record_id)
      assert [%{name: "Grep", result: "one hit"}] = Transcript.tool_uses(record_id)
    end

    test "redacts workspace secrets out of the transcript before it hits disk" do
      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "checks-transcript-ws-#{System.unique_integer([:positive])}",
          worker_env: %{
            "MCP_SCOPE_TOKEN" => %{"value" => "tok_reviewsecret", "secret" => true}
          }
        })

      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": []}), %{}, @stream_json}
      end)

      record_id = "review-record-#{System.unique_integer([:positive])}"

      assert {:ok, [], %{}} =
               Checks.run(@diff, %{review_record_id: record_id, workspace: ws})

      {:ok, lines} = Transcript.read_lines(record_id)
      refute Enum.any?(lines, &(&1 =~ "tok_reviewsecret"))
      assert Enum.any?(lines, &(&1 =~ "[REDACTED]"))
    end

    test "captures the output of a failed reviewer invocation too" do
      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:error, {:claude_failed, 1, "boom"}, "boom\ncrashed"}
      end)

      record_id = "review-record-#{System.unique_integer([:positive])}"

      assert {:error, {:claude_failed, 1, "boom"}} =
               Checks.run(@diff, %{review_record_id: record_id})

      assert {:ok, ["boom", "crashed"]} = Transcript.read_lines(record_id)
    end

    test "an invoker that returns no raw output writes no transcript (unchanged behavior)" do
      record_id = "review-record-#{System.unique_integer([:positive])}"

      assert {:ok, []} = Checks.run(@diff, %{review_record_id: record_id})

      refute Transcript.exists?(record_id)
    end
  end

  describe "enterprise endpoint env & redaction" do
    test "build_invoke_env/1 resolves secret: credential_ref for a workspace's Claude account" do
      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "checks-ep-ws-#{System.unique_integer([:positive])}",
          secrets: %{"review_gw_key" => "review-secret-val"}
        })

      {:ok, acct} =
        Archeto.Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "checks-ep-#{System.unique_integer([:positive])}",
          "endpoint_config" => %{
            "kind" => "custom_base_url",
            "base_url" => "https://review-gw.corp.internal",
            "credential_ref" => "secret:review_gw_key",
            "credential_env_var" => "CORP_GATEWAY_KEY"
          }
        })

      {:ok, _} = Archeto.Accounts.attach_workspace(ws.id, :claude, acct.id)

      env = Map.new(Checks.build_invoke_env(ws))
      assert env["ANTHROPIC_BASE_URL"] == "https://review-gw.corp.internal"
      assert env["CORP_GATEWAY_KEY"] == "review-secret-val"

      record_id = "review-ep-redact-#{System.unique_integer([:positive])}"

      Application.put_env(:archeto, :code_review_invoker, fn _prompt, _state ->
        {:ok, ~s({"findings": []}), %{},
         ~s({"type":"result","result":"leak review-secret-val"}\n)}
      end)

      assert {:ok, [], %{}} = Checks.run(@diff, %{review_record_id: record_id, workspace: ws})
      {:ok, lines} = Transcript.read_lines(record_id)
      refute Enum.any?(lines, &(&1 =~ "review-secret-val"))
      assert Enum.any?(lines, &(&1 =~ "[REDACTED]"))
    end
  end

  # bd-cb9yxg (K8S-4d): the default invoker of a Tier-2 review (`review_cwd`) delegates to a
  # node as a read-only RunSpec under remote placement, and runs on the server only when
  # placement allows the server.
  describe "Tier-2 placement (bd-cb9yxg)" do
    alias Archeto.NodeAgent.RunSpec

    @stream Enum.join(
              [
                ~s({"type":"system","subtype":"init","model":"claude-opus-5","session_id":"s-1"}),
                ~s({"type":"result","subtype":"success","result":"{\\"findings\\": [{\\"severity\\":\\"warning\\",\\"file\\":\\"lib/foo.ex\\",\\"line\\":1,\\"message\\":\\"from the node\\"}]}"})
              ],
              "\n"
            )

    defmodule FakeExecutor do
      @moduledoc false
      # What `Executor.Node` does for the owner, without a node: records the spec, then
      # sends the Port-shaped messages of a run that printed `stream` and exited 0.
      def prepare(node, spec, opts) do
        test = Application.fetch_env!(:archeto, :checks_test_pid)
        send(test, {:assigned, node, spec, opts})
        {:ok, %{handle: {:remote, {node.id, spec["run"], make_ref()}}, owner: opts[:owner]}}
      end

      def open(%{handle: handle, owner: owner}) do
        stream = Application.fetch_env!(:archeto, :checks_test_stream)

        for line <- String.split(stream, "\n"), do: send(owner, {handle, {:data, {:eol, line}}})
        send(owner, {handle, {:exit_status, 0}})
        {:ok, handle}
      end

      def release(handle),
        do: send(Application.fetch_env!(:archeto, :checks_test_pid), {:released, handle})
    end

    setup do
      Application.put_env(:archeto, :code_review_invoker, nil)
      Application.delete_env(:archeto, :code_review_invoker)
      Application.put_env(:archeto, :checks_test_pid, self())
      Application.put_env(:archeto, :checks_test_stream, @stream)

      proxy =
        Path.join(System.tmp_dir!(), "checks-proxy-#{System.unique_integer([:positive])}.sock")

      File.write!(proxy, "")

      Application.put_env(:archeto, :code_review_remote,
        executor: FakeExecutor,
        timeout_ms: 5_000,
        prepare: fn opts ->
          send(self(), {:prepared, opts})

          {:ok,
           %{
             name: "arb-review-t",
             image: %{
               tag: "localhost/x:1",
               plan: nil,
               ref: "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
             },
             worktree: opts[:worktree_path],
             home: Path.join(opts[:tmp_dir], "home"),
             config_dir: Path.join(opts[:tmp_dir], "claude-config"),
             config_files: %{},
             tmp_dir: opts[:tmp_dir],
             prompt_paths: [],
             network: [proxy_socket: proxy, socat: "socat"],
             env: [],
             services: [],
             limits: %{},
             checkout: %{
               home: opts[:worktree_path],
               branch: "arbiter/review",
               base: "main",
               seeded_paths: [],
               config_dir: Path.join(opts[:tmp_dir], "claude-config"),
               read_only?: true
             },
             task_id: opts[:task_id]
           }}
        end
      )

      on_exit(fn ->
        File.rm(proxy)

        for key <- [:code_review_remote, :checks_test_pid, :checks_test_stream],
            do: Application.delete_env(:archeto, key)
      end)

      :ok
    end

    defp tier2_ws(placement) do
      %Workspace{
        id: "ws-tier2",
        config: %{
          "worker" => %{"placement" => placement},
          "agent" => %{"security" => %{"sandbox" => %{"backend" => "podman"}}}
        }
      }
    end

    defp tier2_state(ws, extra \\ %{}) do
      Map.merge(
        %{
          adapter: __MODULE__.StubAdapter,
          mr_ref: "octo/widget#42",
          pr: %{head_sha: "deadbeef"},
          review_cwd: Path.join(System.tmp_dir!(), "no-such-tier2-clone"),
          workspace: ws
        },
        extra
      )
    end

    test "under remote placement the review is a read-only RunSpec delegated to the node" do
      node = %{id: "node-a", name: "a"}

      assert {:ok, [finding], usage} =
               Checks.run(@diff, tier2_state(tier2_ws("remote_only"), %{review_node: node}))

      assert finding.message == "from the node"
      assert usage.model == "claude-opus-5"

      assert_received {:assigned, ^node, spec, opts}
      assert {:ok, %RunSpec{} = validated} = RunSpec.validate(spec)
      assert validated.checkout.read_only?
      assert spec["checkout"]["read_only"] == true

      # the reviewer's write tools stay denied wherever it runs
      command = Enum.join(spec["command"], " ")
      assert command =~ "--disallowedTools" or command =~ "--settings"
      assert command =~ "Edit"
      assert command =~ "/opt/arbiter/cli/claude"

      assert %{read_only?: true} = opts[:checkout]
      assert_received {:released, {:remote, _}}
    end

    test "a remote_only workspace never runs a Tier-2 review on the server" do
      # no :review_node: it was not placed (or no node was free). Whatever `claude` the
      # host has, the PR head is not handed to it.
      assert {:error, {:placement_held, _}} =
               Checks.run(@diff, tier2_state(tier2_ws("remote_only")))

      refute_received {:assigned, _, _, _}
    end

    test "a node failure is an error, not a clean approval" do
      Application.put_env(:archeto, :checks_test_stream, ~s({"type":"system","subtype":"init"}))

      defmodule FailingExecutor do
        @moduledoc false
        def prepare(_node, _spec, _opts), do: {:error, {:refused, :image_pull_failed}}
        def open(_), do: {:error, :unused}
      end

      Application.put_env(
        :archeto,
        :code_review_remote,
        Application.fetch_env!(:archeto, :code_review_remote)
        |> Keyword.put(:executor, FailingExecutor)
      )

      assert {:error, {:refused, :image_pull_failed}} =
               Checks.run(
                 @diff,
                 tier2_state(tier2_ws("remote_only"), %{review_node: %{id: "node-a"}})
               )
    end

    @tag :tmp_dir
    test "when placement allows local, the review runs the host's claude and no node is asked",
         %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      claude = Path.join(bin, "claude")
      File.write!(claude, "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '#{local_stream()}'\n")
      File.chmod!(claude, 0o755)

      path = System.get_env("PATH")
      System.put_env("PATH", bin <> ":" <> path)
      on_exit(fn -> System.put_env("PATH", path) end)

      cwd = Path.join(dir, "checkout")
      File.mkdir_p!(cwd)

      for placement <- ["local_only", "prefer_local", "prefer_remote"] do
        state = tier2_state(tier2_ws(placement), %{review_cwd: cwd})
        assert {:ok, [finding], _usage} = Checks.run(@diff, state)
        assert finding.message == "from the host"
      end

      refute_received {:assigned, _, _, _}
    end

    defp local_stream do
      ~s({"type":"result","subtype":"success","result":"{\\"findings\\": [{\\"severity\\":\\"warning\\",\\"file\\":\\"lib/foo.ex\\",\\"line\\":1,\\"message\\":\\"from the host\\"}]}"})
    end
  end
end
