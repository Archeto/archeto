defmodule Archeto.Worker.CliFetcher.SchedulerTest do
  use Archeto.DataCase, async: false

  import Req.Test, only: [set_req_test_to_shared: 1]

  alias Archeto.Settings
  alias Archeto.Worker.CliFetcher.Cache
  alias Archeto.Worker.CliFetcher.Fixtures
  alias Archeto.Worker.CliFetcher.Scheduler

  @moduletag :tmp_dir

  setup :set_req_test_to_shared

  setup ctx do
    on_exit(fn ->
      Settings.set_worker_cli_versions(nil)
      Settings.set_worker_cli_set_hold(nil)
    end)

    # agy (bd-2esasx) is a code pin with its own archive URL and SHA-512.
    agy_archive = Fixtures.tgz([{"antigravity", "AGY-ELF", 0o755}])
    agy_path = "/antigravity-public/agy/cli_linux_x64.tar.gz"

    fetch_opts =
      Fixtures.base_opts(Path.join(ctx.tmp_dir, "cli-cache"),
        work_dir: ctx.tmp_dir,
        sets_root: Path.join(ctx.tmp_dir, "cli-sets"),
        arb_version: "1.2.3",
        agy_releases: %{
          "1.5.9" => %{
            "linux-x64" =>
              {"https://storage.test" <> agy_path,
               Base.encode16(:crypto.hash(:sha512, agy_archive), case: :lower)}
          }
        }
      )

    routes =
      Fixtures.claude_routes(["2.1.308", "2.1.310"])
      |> Map.put(agy_path, {200, "application/gzip", agy_archive})
      |> Map.merge(Fixtures.codex_routes(["0.164.0"]))
      |> Map.merge(Fixtures.arb_routes("1.2.3"))

    Fixtures.serve(routes)
    {:ok, fetch_opts: fetch_opts}
  end

  defp start(ctx, extra \\ []) do
    opts =
      extra ++
        [
          name: nil,
          enabled: true,
          initial_delay_ms: :infinity,
          fill_delay_ms: :infinity,
          fetch_opts: ctx.fetch_opts
        ]

    start_supervised!({Scheduler, opts})
  end

  test "is off unless enabled" do
    assert :ignore = Scheduler.start_link(enabled: false, name: nil)
  end

  test "run_now bumps the pins, caches every CLI including arb, and reports", ctx do
    {:ok, _} = Settings.set_worker_cli_versions(%{"claude" => "2.1.308", "codex" => "0.164.0"})
    pid = start(ctx)

    report = Scheduler.run_now(pid)
    assert report.bump["claude"] == {:bumped, "2.1.308", "2.1.310"}
    assert report.bump["codex"] == {:current, "0.164.0"}
    assert report.ensured == %{"claude" => :ok, "codex" => :ok, "agy" => :ok, "arb" => :ok}

    for {name, version} <- [
          {"claude", "2.1.310"},
          {"codex", "0.164.0"},
          {"agy", "1.5.9"},
          {"arb", "1.2.3"}
        ] do
      assert {:ok, _} = Cache.lookup(name, version, ctx.fetch_opts)
    end

    status = Scheduler.status(pid)
    assert status.enabled
    assert status.latest == %{"claude" => "2.1.310", "codex" => "0.164.0"}
    assert %DateTime{} = status.checked_at
  end

  test "the boot fill caches the pinned CLIs without waiting for the daily run", ctx do
    {:ok, _} = Settings.set_worker_cli_versions(%{"claude" => "2.1.308", "codex" => "0.164.0"})
    pid = start(ctx)

    # The boot timer's message, sent by hand; the task it starts is awaited by its pid.
    send(pid, :fill)
    %Task{pid: task} = :sys.get_state(pid).task
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000
    _ = :sys.get_state(pid)

    assert Scheduler.status(pid).ensured == %{
             "claude" => :ok,
             "codex" => :ok,
             "agy" => :ok,
             "arb" => :ok
           }

    for {name, version} <- [
          {"claude", "2.1.308"},
          {"codex", "0.164.0"},
          {"agy", "1.5.9"},
          {"arb", "1.2.3"}
        ] do
      assert {:ok, _} = Cache.lookup(name, version, ctx.fetch_opts)
    end

    # It is not the daily job: nothing was bumped and no check is recorded.
    status = Scheduler.status(pid)
    assert status.checked_at == nil
    assert Settings.worker_cli_versions()["claude"] == "2.1.308"
  end

  test "bd-dd15zd: a fresh install (nothing pinned) runs the full run right after the boot fill",
       ctx do
    assert Settings.worker_cli_versions() in [nil, %{}]
    pid = start(ctx)

    await_task = fn ->
      %Task{pid: task} = :sys.get_state(pid).task
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      _ = :sys.get_state(pid)
    end

    send(pid, :fill)
    await_task.()

    # The fill found claude and codex unpinned, so the full run was started behind it.
    assert %Task{} = :sys.get_state(pid).task
    await_task.()

    assert %DateTime{} = Scheduler.status(pid).checked_at
    assert Settings.worker_cli_versions()["claude"] == "2.1.310"
  end

  test "while held it still reports what is available but changes nothing", ctx do
    {:ok, _} = Settings.set_worker_cli_versions(%{"claude" => "2.1.308", "codex" => "0.164.0"})
    {:ok, _} = Settings.set_worker_cli_set_hold("a1b2c3d4")
    pid = start(ctx)

    report = Scheduler.run_now(pid)
    assert report.bump["claude"] == {:held, "a1b2c3d4"}
    assert Settings.worker_cli_versions()["claude"] == "2.1.308"
    assert Scheduler.status(pid).latest["claude"] == "2.1.310"
  end

  test "an upstream failure is reported, not raised", ctx do
    Fixtures.serve(%{})
    pid = start(ctx)

    report = Scheduler.run_now(pid)
    assert {:error, _} = report.bump["claude"]
    assert Process.alive?(pid)
    assert Scheduler.status(pid).latest == %{"claude" => nil, "codex" => nil}
  end

  # #2024: versions the bump replaced are removed, so the cache stops growing.
  defp cache_old!(ctx, name, versions) do
    for version <- versions do
      staged = Path.join(ctx.tmp_dir, "old-#{name}-#{version}")
      File.mkdir_p!(staged)
      File.write!(Path.join(staged, name), "#{name}-#{version}")

      {:ok, _} =
        Cache.put(
          name,
          version,
          staged,
          [{name, 0o755}],
          %{source: "s", integrity: "i", main: name},
          ctx.fetch_opts
        )
    end

    old = System.os_time(:second) - 7200

    for path <- Path.wildcard(Path.join(ctx.fetch_opts[:root], "**")), File.regular?(path) do
      File.touch!(path, old)
    end
  end

  defp cached?(ctx, name, version),
    do: match?({:ok, _}, Cache.lookup(name, version, ctx.fetch_opts))

  test "a full run prunes the versions rollback does not need", ctx do
    {:ok, _} = Settings.set_worker_cli_versions(%{"claude" => "2.1.308", "codex" => "0.164.0"})
    cache_old!(ctx, "claude", ~w(2.1.301 2.1.302 2.1.303))
    pid = start(ctx)

    Scheduler.run_now(pid)

    refute cached?(ctx, "claude", "2.1.301")
    for v <- ~w(2.1.302 2.1.303 2.1.310), do: assert(cached?(ctx, "claude", v))
  end

  test "a CLI whose pinned version could not be cached keeps every version", ctx do
    {:ok, _} = Settings.set_worker_cli_versions(%{"claude" => "2.1.999", "codex" => "0.164.0"})
    {:ok, _} = Settings.set_worker_cli_set_hold("a1b2c3d4")
    cache_old!(ctx, "claude", ~w(2.1.301 2.1.302 2.1.303 2.1.304))
    cache_old!(ctx, "codex", ~w(0.1.1 0.1.2 0.1.3))
    pid = start(ctx)

    report = Scheduler.run_now(pid)

    assert {:error, _} = report.ensured["claude"]
    for v <- ~w(2.1.301 2.1.302 2.1.303 2.1.304), do: assert(cached?(ctx, "claude", v))
    refute cached?(ctx, "codex", "0.1.1")
  end

  test "the boot fill does not prune", ctx do
    {:ok, _} = Settings.set_worker_cli_versions(%{"claude" => "2.1.308", "codex" => "0.164.0"})
    cache_old!(ctx, "claude", ~w(2.1.301 2.1.302 2.1.303))
    pid = start(ctx)

    send(pid, :fill)
    %Task{pid: task} = :sys.get_state(pid).task
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000

    assert cached?(ctx, "claude", "2.1.301")
  end

  test "status/1 of a scheduler that is not running
 is a disabled placeholder" do
    assert %{enabled: false, checked_at: nil} = Scheduler.status(:nonexistent_cli_scheduler)
  end
end
