defmodule Archeto.Worker.ModelUnavailableRetryTest do
  @moduledoc """
  When a run stops as `:model_unavailable` before any work, retry once on the
  next healthy provider in the pool instead of parking the ticket; when no
  other healthy provider is available (or work was already done, or a retry was
  already attempted), park as today.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Accounts.{ProviderAccount, WorkspaceProviderAccount}
  alias Archeto.Agents.{AuthHold, CredentialWatchdog, ProviderPool}
  alias Archeto.Messages.Message
  alias Archeto.Quota.{AnthropicQuota, CodexQuota}
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.TestSandbox
  alias Archeto.Worker.{BranchNamer, Dispatch, ModelUnavailableRetry, StopReason, Worktree}
  alias Archeto.Workers.Run

  require Ash.Query

  @moduletag :capture_log

  @repo "mu/repo"

  @codex_model_unavailable_stub """
  echo "codex $@" >> "$ARB_STUB_LOG"
  echo '{"type":"turn.failed","error":{"message":"{\\"type\\":\\"error\\",\\"status\\":400,\\"error\\":{\\"type\\":\\"invalid_request_error\\",\\"message\\":\\"The '\''gpt-5.6-terra'\'' model is not supported when using Codex with a ChatGPT account.\\"}}"}}'
  exit 1
  """

  @claude_model_unavailable_stub """
  echo "claude $@" >> "$ARB_STUB_LOG"
  echo 'Error: invalid model selection: claude-unknown'
  exit 1
  """

  @claude_commit_and_done_stub """
  echo "claude $@" >> "$ARB_STUB_LOG"
  echo "done" > result.txt
  git add result.txt
  git -c user.email=t@e.com -c user.name=T -c commit.gpgsign=false commit -q -m "work"
  echo '{"type":"assistant","message":{"content":[{"type":"text","text":"arb done"}]}}'
  exit 0
  """

  @agy_commit_and_done_stub """
  echo "agy $@" >> "$ARB_STUB_LOG"
  echo "done" > result.txt
  git add result.txt
  git -c user.email=t@e.com -c user.name=T -c commit.gpgsign=false commit -q -m "work"
  echo "arb done"
  exit 0
  """

  setup do
    claude_credential_env!()

    sandbox = TestSandbox.provision!("model-unavailable")
    write_stub!(sandbox, "codex", @codex_model_unavailable_stub)
    write_stub!(sandbox, "claude", @claude_commit_and_done_stub)

    put_app_env(:archeto, :worktree_root, sandbox.worktree_root)
    put_app_env(:archeto, :repo_paths, %{@repo => sandbox.repo})

    {:ok, _} = AuthHold.reset(:all)
    CredentialWatchdog.reset()
    :ets.delete_all_objects(:arbiter_provider_circuit_breakers)

    on_exit(fn ->
      {:ok, _} = AuthHold.reset(:all)
      CredentialWatchdog.reset()
      :ets.delete_all_objects(:arbiter_provider_circuit_breakers)
      TestSandbox.own_live_workers!(sandbox)
    end)

    %{sandbox: sandbox}
  end

  describe "retrying once on another healthy provider in the pool" do
    test "agent.type pool: retries once on the next healthy provider when codex stops as model_unavailable before any work",
         %{sandbox: sandbox} do
      ws =
        Ash.create!(Workspace, %{
          name: "mu-pool-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude"]}}
        })

      task = ready_task!(ws, "codex model unavailable retries on claude")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      # First run stops with model_unavailable on codex; second run dispatches
      # on claude and succeeds (closing the task).
      eventually(fn -> reload(task).state == :closed end)

      runs = runs(task.id)
      assert [first, second] = runs
      assert first.provider == "codex"
      assert first.outcome == :failed
      assert first.stop_category == "model_unavailable"

      assert second.provider == "claude"
      assert second.outcome == :succeeded

      # The first run's worker_stopped escalation is resolved when requeued.
      escalations =
        Message
        |> Ash.Query.filter(task_ref == ^task.id and kind == :escalation)
        |> Ash.read!()

      assert Enum.all?(escalations, &(not is_nil(&1.resolved_at)))

      log = File.read!(sandbox.log)
      assert log =~ "codex "
      assert log =~ "claude "
    end

    test "most_quota routing: clears the codex pin and retries once on claude",
         %{sandbox: _sandbox} do
      ws =
        Ash.create!(Workspace, %{
          name: "mu-routed-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"routing" => %{"provider_selection" => "most_quota"}}
        })

      codex = account!(:codex)
      claude = account!(:claude)
      allow!(ws, codex, 0)
      allow!(ws, claude, 1)
      codex_used!(codex, 10.0)
      claude_used!(claude, 0.70)

      task = ready_task!(ws, "routed codex retries on claude")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn -> reload(task).state == :closed end)

      assert [first, second] = runs(task.id)
      assert first.provider == "codex"
      assert first.stop_category == "model_unavailable"
      assert second.provider == "claude"
      assert second.outcome == :succeeded
      assert reload(task).implementer_account_id == claude.id
    end

    test "retries at most once even when the fallback provider also stops as model_unavailable",
         %{sandbox: sandbox} do
      write_stub!(sandbox, "claude", @claude_model_unavailable_stub)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-once-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude", "gemini"]}}
        })

      task = ready_task!(ws, "only retries once")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn ->
        runs = runs(task.id)
        length(runs) == 2 and Enum.all?(runs, &(&1.outcome == :failed))
      end)

      assert_stays(fn ->
        reload(task).state == :active and length(runs(task.id)) == 2
      end)

      assert [first, second] = runs(task.id)
      assert first.provider == "codex"
      assert first.stop_category == "model_unavailable"
      assert second.provider == "claude"
      assert second.stop_category == "model_unavailable"
    end

    test "constrained ticket: retries on next allowed provider instead of re-picking failed codex",
         %{sandbox: sandbox} do
      write_stub!(sandbox, "agy", @agy_commit_and_done_stub)
      write_stub!(sandbox, "gemini", @agy_commit_and_done_stub)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-constrained-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["claude", "codex", "gemini"]}}
        })

      task =
        ready_task!(ws, "constrained codex retries on gemini",
          provider_constraint: %{"exclude" => ["claude"]}
        )

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn -> reload(task).state == :closed end)

      assert [first, second] = runs(task.id)
      assert first.provider == "codex"
      assert first.stop_category == "model_unavailable"
      assert second.provider == "gemini"
      assert second.outcome == :succeeded
    end

    test "Dispatch.dispatch with :exclude_providers honors provider_constraint even when raw pool pick is constrained out",
         %{sandbox: sandbox} do
      write_stub!(sandbox, "agy", @agy_commit_and_done_stub)
      write_stub!(sandbox, "gemini", @agy_commit_and_done_stub)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-direct-exclude-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["claude", "codex", "gemini"]}}
        })

      task =
        ready_task!(ws, "direct exclude_providers with constraint",
          provider_constraint: %{"exclude" => ["claude"]}
        )

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20,
                 exclude_providers: [:codex]
               )

      eventually(fn -> reload(task).state == :closed end)

      assert [only] = runs(task.id)
      assert only.provider == "gemini"
      assert only.outcome == :succeeded
    end

    test "AuthHold on second pool entry: skips held provider and retries on third healthy provider",
         %{sandbox: sandbox} do
      reason = StopReason.classify(1, ["401 Unauthorized"])
      assert :counted = AuthHold.record_death(Archeto.Agents.Gemini, reason)
      assert :opened = AuthHold.record_death(Archeto.Agents.Gemini, reason)
      assert AuthHold.open?(Archeto.Agents.Gemini)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-authhold-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "gemini", "claude"]}}
        })

      task = ready_task!(ws, "skips auth-held gemini")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn -> reload(task).state == :closed end)

      assert [first, second] = runs(task.id)
      assert first.provider == "codex"
      assert first.stop_category == "model_unavailable"
      assert second.provider == "claude"
      assert second.outcome == :succeeded

      log = File.read!(sandbox.log)
      refute log =~ "agy "
      refute log =~ "gemini "
    end

    test "explicit :model opt is dropped when retrying on a different provider",
         %{sandbox: sandbox} do
      ws =
        Ash.create!(Workspace, %{
          name: "mu-model-opt-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude"]}}
        })

      task = ready_task!(ws, "explicit model dropped on provider switch")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20,
                 model: "gpt-5.6-terra"
               )

      eventually(fn -> reload(task).state == :closed end)

      assert [first, second] = runs(task.id)
      assert first.provider == "codex"
      assert first.model == "gpt-5.6-terra"
      assert first.stop_category == "model_unavailable"
      assert second.provider == "claude"
      assert second.outcome == :succeeded
      assert second.model != "gpt-5.6-terra"

      claude_calls =
        sandbox.log
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.filter(&String.starts_with?(&1, "claude "))

      assert [_ | _] = claude_calls
      refute Enum.any?(claude_calls, &String.contains?(&1, "gpt-5.6-terra"))
    end

    test "failed retry dispatch restores parked :active state and escalation instead of stranding :queued" do
      ws =
        Ash.create!(Workspace, %{
          name: "mu-restore-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude"]}}
        })

      task = ready_task!(ws, "restore parked state when retry dispatch fails")
      {:ok, active} = Issue.start_work(task)

      worker_state = %{
        meta: %{
          provider: "codex",
          stop_reason: %{category: :model_unavailable, summary: "model unavailable"},
          tool_call_count: 0
        }
      }

      assert {:retried, :claude} =
               ModelUnavailableRetry.handle(
                 active.id,
                 self(),
                 worker_state,
                 [],
                 force: true,
                 start_claude: true,
                 repo: "nonexistent/repo"
               )

      eventually(fn ->
        reloaded = reload(active)
        reloaded.state == :active and reloaded.attention_cause == :run_crashed
      end)

      assert [escalation] =
               Message
               |> Ash.Query.filter(
                 task_ref == ^active.id and kind == :escalation and is_nil(resolved_at)
               )
               |> Ash.read!()

      assert escalation.escalation_kind == :worker_stopped
    end
  end

  describe "when no other healthy provider exists, parks as today" do
    test "single-provider pool leaves task active and escalation open" do
      ws =
        Ash.create!(Workspace, %{
          name: "mu-single-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => "codex"}}
        })

      task = ready_task!(ws, "single provider parks")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn ->
        match?([%{outcome: :failed, stop_category: "model_unavailable"}], runs(task.id))
      end)

      assert_stays(fn ->
        reload(task).state == :active and length(runs(task.id)) == 1
      end)

      assert [escalation] =
               Message
               |> Ash.Query.filter(task_ref == ^task.id and kind == :escalation)
               |> Ash.read!()

      assert escalation.escalation_kind == :worker_stopped
      assert is_nil(escalation.resolved_at)
    end

    test "multi-provider pool where the other provider is unhealthy parks as today" do
      ProviderPool.mark_exhausted(:claude)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-unhealthy-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude"]}}
        })

      task = ready_task!(ws, "other provider unhealthy parks")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn ->
        match?([%{outcome: :failed, stop_category: "model_unavailable"}], runs(task.id))
      end)

      assert_stays(fn ->
        reload(task).state == :active and length(runs(task.id)) == 1
      end)

      assert [%{escalation_kind: :worker_stopped, resolved_at: nil}] =
               Message
               |> Ash.Query.filter(task_ref == ^task.id and kind == :escalation)
               |> Ash.read!()
    end

    test "if work was already committed before model_unavailable, keeps worktree and parks as today",
         %{sandbox: sandbox} do
      write_stub!(sandbox, "codex", """
      echo work > work.txt
      git add work.txt
      git -c user.email=t@e.com -c user.name=T -c commit.gpgsign=false commit -q -m "partial work"
      #{@codex_model_unavailable_stub}
      """)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-work-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude"]}}
        })

      task = ready_task!(ws, "work before model unavailable parks")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn ->
        match?([%{outcome: :failed, stop_category: "model_unavailable"}], runs(task.id))
      end)

      assert_stays(fn ->
        reload(task).state == :active and length(runs(task.id)) == 1
      end)

      assert File.dir?(Worktree.worktree_path(BranchNamer.derive(task)))
    end

    test "if codex executed a tool call before model_unavailable, parks as today",
         %{sandbox: sandbox} do
      write_stub!(sandbox, "codex", """
      echo "codex $@" >> "$ARB_STUB_LOG"
      echo '{"type":"item.started","item":{"id":"cmd-1","type":"command_execution","command":"echo hi","status":"in_progress"}}'
      echo '{"type":"item.completed","item":{"id":"cmd-1","type":"command_execution","command":"echo hi","aggregated_output":"hi","exit_code":0,"status":"completed"}}'
      echo '{"type":"turn.failed","error":{"message":"{\\"type\\":\\"error\\",\\"status\\":400,\\"error\\":{\\"type\\":\\"invalid_request_error\\",\\"message\\":\\"The '\''gpt-5.6-terra'\'' model is not supported when using Codex with a ChatGPT account.\\"}}"}}'
      exit 1
      """)

      ws =
        Ash.create!(Workspace, %{
          name: "mu-codex-tool-#{System.unique_integer([:positive])}",
          prefix: "mu",
          config: %{"agent" => %{"type" => ["codex", "claude"]}}
        })

      task = ready_task!(ws, "codex tool call before model unavailable parks")

      assert {:ok, _} =
               Dispatch.dispatch(task.id,
                 force: true,
                 repo: @repo,
                 start_claude: true,
                 interval_ms: 20
               )

      eventually(fn ->
        match?([%{outcome: :failed, stop_category: "model_unavailable"}], runs(task.id))
      end)

      assert_stays(fn ->
        reload(task).state == :active and length(runs(task.id)) == 1
      end)

      assert [%{escalation_kind: :worker_stopped, resolved_at: nil}] =
               Message
               |> Ash.Query.filter(task_ref == ^task.id and kind == :escalation)
               |> Ash.read!()
    end
  end

  # ---- helpers --------------------------------------------------------------

  defp write_stub!(sandbox, name, body) do
    path = Path.join(sandbox.bin, name)
    File.write!(path, "#!/bin/sh\nARB_STUB_LOG=#{sandbox.log}\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp ready_task!(ws, title, extra_attrs \\ %{}) do
    attrs =
      Map.merge(
        %{title: title, workspace_id: ws.id, acceptance: "It works."},
        Map.new(extra_attrs)
      )

    {:ok, task} = Ash.create(Issue, attrs)
    {:ok, task} = Ash.update(task, %{}, action: :promote_to_ready)
    task
  end

  defp account!(provider) do
    Ash.create!(ProviderAccount, %{
      provider: provider,
      slug: "#{provider}-#{System.unique_integer([:positive])}"
    })
  end

  defp allow!(ws, account, position) do
    Ash.create!(WorkspaceProviderAccount, %{
      workspace_id: ws.id,
      provider: account.provider,
      provider_account_id: account.id,
      implementer_position: position
    })
  end

  defp claude_used!(account, u5) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Ash.create!(AnthropicQuota, %{
      provider_account_id: account.id,
      provider: "claude",
      utilization_5h: u5,
      reset_5h_at: DateTime.add(now, 9_000, :second),
      status_5h: "allowed",
      utilization_7d: 0.0,
      reset_7d_at: DateTime.add(now, 302_400, :second),
      status_7d: "allowed",
      captured_at: now
    })
  end

  defp codex_used!(account, pct) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Ash.create!(CodexQuota, %{
      provider_account_id: account.id,
      provider: "codex",
      session_used_percent: pct,
      session_reset_at: DateTime.add(now, 3_600, :second),
      weekly_used_percent: 0.0,
      weekly_reset_at: DateTime.add(now, 302_400, :second),
      limit_reached: false,
      captured_at: now
    })
  end

  defp reload(task), do: Ash.get!(Issue, task.id)

  defp runs(task_id) do
    Run
    |> Ash.Query.filter(task_id == ^task_id)
    |> Ash.Query.sort(started_at: :asc)
    |> Ash.read!()
  end

  defp eventually(fun, timeout_ms \\ 5_000, step_ms \\ 20) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_eventually(fun, deadline, step_ms)
  end

  defp do_eventually(fun, deadline, step_ms) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("eventually/2 timed out")

      true ->
        Process.sleep(step_ms)
        do_eventually(fun, deadline, step_ms)
    end
  end

  defp assert_stays(fun, window_ms \\ 500, step_ms \\ 25) do
    deadline = System.monotonic_time(:millisecond) + window_ms
    do_stays(fun, deadline, step_ms)
  end

  defp do_stays(fun, deadline, step_ms) do
    assert fun.()

    if System.monotonic_time(:millisecond) < deadline do
      Process.sleep(step_ms)
      do_stays(fun, deadline, step_ms)
    end
  end
end
