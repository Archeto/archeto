defmodule Archeto.Worker.CliFetcher.PruneTest do
  use Archeto.DataCase, async: false

  alias Archeto.Settings
  alias Archeto.Worker.CliFetcher.Cache
  alias Archeto.Worker.CliFetcher.Prune
  alias Archeto.Workers.Run

  @moduletag :tmp_dir

  setup ctx do
    on_exit(fn -> Settings.set_worker_cli_set_hold(nil) end)

    {:ok,
     root: Path.join(ctx.tmp_dir, "cli-cache"),
     sets_root: Path.join(ctx.tmp_dir, "cli-sets"),
     pins: %{"claude" => "2.1.5", "codex" => "0.1.5"}}
  end

  defp run!(ctx, extra \\ []) do
    opts =
      Keyword.merge(
        [root: ctx.root, sets_root: ctx.sets_root, pins: ctx.pins, arb_version: "1.2.3"],
        extra
      )

    {:ok, report} = Prune.run(opts)
    report
  end

  # One entry of `name` at `version`: a file of its own plus, for `shared`, one
  # file with identical bytes across versions.
  defp put!(ctx, name, version, extra \\ []) do
    staged = Path.join(ctx.tmp_dir, "staged-#{System.unique_integer([:positive])}")
    File.mkdir_p!(staged)

    files =
      [{name, "#{name}-#{version}-bytes"}] ++
        for shared <- Keyword.get(extra, :shared, []), do: {shared, "#{shared}-shared-bytes"}

    for {path, bytes} <- files, do: File.write!(Path.join(staged, path), bytes)

    {:ok, entry} =
      Cache.put(
        name,
        version,
        staged,
        Enum.map(files, fn {path, _} -> {path, 0o755} end),
        %{source: "https://example.test/x", integrity: "sha256-x", main: name},
        root: ctx.root,
        platform: Keyword.get(extra, :platform, "linux-x64")
      )

    entry
  end

  # Make everything under the cache look `seconds` old.
  defp age!(ctx, seconds \\ 7200) do
    then_ = System.os_time(:second) - seconds

    for path <- Path.wildcard(Path.join(ctx.root, "**"), match_dot: true), File.regular?(path) do
      File.touch!(path, then_)
    end
  end

  defp versions(ctx, name, platform \\ "linux-x64") do
    Path.wildcard(Path.join([ctx.root, "entries", name, "*-#{platform}.json"]))
    |> Enum.map(&String.replace_suffix(Path.basename(&1), "-#{platform}.json", ""))
    |> Enum.sort()
  end

  defp objects(ctx),
    do:
      Path.wildcard(Path.join(ctx.root, "objects/*/*"))
      |> Enum.map(&Path.basename/1)
      |> Enum.sort()

  defp shas(entries),
    do:
      entries |> Enum.flat_map(& &1.files) |> Enum.map(& &1.sha256) |> Enum.uniq() |> Enum.sort()

  defp write_set!(ctx, set8, clis) do
    dir = Path.join(ctx.sets_root, set8)
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "manifest.json"),
      Jason.encode!(%{
        "set8" => set8,
        "clis" => for({name, version} <- clis, do: %{"name" => name, "version" => version})
      })
    )

    Path.join(dir, "manifest.json")
  end

  defp live_run!(attrs) do
    Ash.create!(
      Run,
      Map.merge(
        %{
          task_id: "bd-#{System.unique_integer([:positive])}",
          repo: "app",
          kind: :implement,
          state: :working,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  test "keeps the pinned version and two previous ones, and drops their unshared objects", ctx do
    entries =
      for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.4 2.1.5), into: %{} do
        {v, put!(ctx, "claude", v, shared: ["rg"])}
      end

    age!(ctx)
    report = run!(ctx)

    assert versions(ctx, "claude") == ~w(2.1.3 2.1.4 2.1.5)
    assert objects(ctx) == shas(for v <- ~w(2.1.3 2.1.4 2.1.5), do: entries[v])

    assert Enum.map(report.versions, &{&1.name, &1.version}) |> Enum.sort() ==
             [{"claude", "2.1.1"}, {"claude", "2.1.2"}]

    assert report.objects == 2
    assert report.freed_bytes >= 2 * byte_size("claude-2.1.1-bytes")

    for v <- ~w(2.1.3 2.1.4 2.1.5) do
      assert {:ok, entry} = Cache.lookup("claude", v, root: ctx.root, platform: "linux-x64")
      assert :ok = Cache.verify(entry)
    end
  end

  test "orders versions numerically, not as text", ctx do
    for v <- ~w(2.1.9 2.1.10 2.1.11 2.1.100), do: put!(ctx, "claude", v)
    age!(ctx)

    run!(ctx, pins: %{"claude" => "2.1.100"})

    assert versions(ctx, "claude") == Enum.sort(~w(2.1.10 2.1.11 2.1.100))
  end

  test "drops versions newer than the pin, but not one just fetched", ctx do
    for v <- ~w(2.1.5 2.1.6), do: put!(ctx, "claude", v)
    age!(ctx)
    put!(ctx, "claude", "2.1.7")

    run!(ctx)

    assert versions(ctx, "claude") == ~w(2.1.5 2.1.7)
  end

  test "keeps the newest three of a CLI with no pin", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.4), do: put!(ctx, "claude", v)
    age!(ctx)

    run!(ctx, pins: %{})

    assert versions(ctx, "claude") == ~w(2.1.2 2.1.3 2.1.4)
  end

  test "prunes each platform separately", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.5) do
      put!(ctx, "claude", v, platform: "linux-x64")
    end

    put!(ctx, "claude", "2.1.1", platform: "linux-arm64")
    age!(ctx)

    run!(ctx)

    assert versions(ctx, "claude") == ~w(2.1.2 2.1.3 2.1.5)
    assert versions(ctx, "claude", "linux-arm64") == ~w(2.1.1)
    assert {:ok, _} = Cache.lookup("claude", "2.1.1", root: ctx.root, platform: "linux-arm64")
  end

  test "keeps the versions a live run's CLI set or harness version names", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.4 2.1.5), do: put!(ctx, "claude", v)
    for v <- ~w(0.1.1 0.1.2 0.1.3 0.1.4 0.1.5), do: put!(ctx, "codex", v)
    age!(ctx)

    path = write_set!(ctx, "aaaaaaaa", [{"claude", "2.1.1"}])
    File.touch!(path, System.os_time(:second) - 30 * 86_400)
    live_run!(%{cli_set: "aaaaaaaa", provider: "claude"})
    live_run!(%{provider: "codex", harness_version: "0.1.1"})

    finished = write_set!(ctx, "bbbbbbbb", [{"claude", "2.1.2"}])
    File.touch!(finished, System.os_time(:second) - 30 * 86_400)
    live_run!(%{cli_set: "bbbbbbbb", provider: "claude", state: :finished, outcome: :succeeded})

    run!(ctx)

    assert versions(ctx, "claude") == ~w(2.1.1 2.1.3 2.1.4 2.1.5)
    assert versions(ctx, "codex") == ~w(0.1.1 0.1.3 0.1.4 0.1.5)
  end

  test "keeps the versions of a recently materialized set (an image build's)", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.4 2.1.5), do: put!(ctx, "claude", v)
    age!(ctx)

    write_set!(ctx, "cccccccc", [{"claude", "2.1.1"}])
    old = write_set!(ctx, "dddddddd", [{"claude", "2.1.2"}])
    File.touch!(old, System.os_time(:second) - 2 * 86_400)

    run!(ctx)

    assert versions(ctx, "claude") == ~w(2.1.1 2.1.3 2.1.4 2.1.5)
  end

  test "keeps the versions of the held set", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.4 2.1.5), do: put!(ctx, "claude", v)
    age!(ctx)

    held = write_set!(ctx, "eeeeeeee", [{"claude", "2.1.1"}])
    File.touch!(held, System.os_time(:second) - 30 * 86_400)
    {:ok, _} = Settings.set_worker_cli_set_hold("eeeeeeee")

    run!(ctx)

    assert "2.1.1" in versions(ctx, "claude")
  end

  test "keeps every version of a CLI not listed in :only", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.5), do: put!(ctx, "claude", v)
    for v <- ~w(0.1.1 0.1.2 0.1.3 0.1.5), do: put!(ctx, "codex", v)
    age!(ctx)

    run!(ctx, only: ["codex"])

    assert versions(ctx, "claude") == ~w(2.1.1 2.1.2 2.1.3 2.1.5)
    assert versions(ctx, "codex") == ~w(0.1.2 0.1.3 0.1.5)
  end

  test "spares recent unreferenced objects (a fetch in progress) and removes old ones", ctx do
    dir = Path.join(ctx.root, "objects/ab")
    File.mkdir_p!(dir)
    old = Path.join(dir, String.duplicate("ab", 32))
    fresh = Path.join(dir, String.duplicate("ac", 32))
    File.write!(old, "orphan")
    File.write!(fresh, "in flight")
    File.touch!(old, System.os_time(:second) - 7200)

    report = run!(ctx)

    refute File.exists?(old)
    assert File.exists?(fresh)
    assert report.objects == 1
    assert report.freed_bytes == byte_size("orphan")
  end

  test "sweeps old temp files and spares recent ones", ctx do
    File.mkdir_p!(Path.join(ctx.root, "objects/ab"))
    File.mkdir_p!(Path.join(ctx.root, "entries/claude"))
    object_tmp = Path.join(ctx.root, "objects/ab/#{String.duplicate("ab", 32)}.tmp17")
    entry_tmp = Path.join(ctx.root, "entries/claude/2.1.5-linux-x64.json.tmp18")
    fresh_tmp = Path.join(ctx.root, "objects/ab/#{String.duplicate("ac", 32)}.tmp19")

    for path <- [object_tmp, entry_tmp, fresh_tmp], do: File.write!(path, "partial")
    for path <- [object_tmp, entry_tmp], do: File.touch!(path, System.os_time(:second) - 7200)

    report = run!(ctx)

    refute File.exists?(object_tmp)
    refute File.exists?(entry_tmp)
    assert File.exists?(fresh_tmp)
    assert report.temp_files == 2
    assert report.freed_bytes == 2 * byte_size("partial")
  end

  test "removes no object while a remaining manifest cannot be read", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.5), do: put!(ctx, "claude", v)
    # A manifest path that cannot be read: its references are unknown.
    File.mkdir_p!(Path.join(ctx.root, "entries/codex/0.1.5-linux-x64.json"))
    age!(ctx)

    report = run!(ctx)

    assert versions(ctx, "claude") == ~w(2.1.2 2.1.3 2.1.5)
    assert length(objects(ctx)) == 4
    assert report.objects == 0
    assert report.objects_skipped =~ "codex"
  end

  test "removes nothing when the live runs cannot be read", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.5), do: put!(ctx, "claude", v)
    age!(ctx)

    opts = [
      root: ctx.root,
      sets_root: ctx.sets_root,
      pins: ctx.pins,
      live_runs: fn -> {:error, :db_down} end
    ]

    assert Prune.run(opts) == {:error, {:in_use_unknown, :db_down}}
    assert versions(ctx, "claude") == ~w(2.1.1 2.1.2 2.1.3 2.1.5)
  end

  test "an absent cache is nothing to prune", ctx do
    report = run!(ctx)
    assert %{versions: [], objects: 0, temp_files: 0, freed_bytes: 0} = report
  end

  test "keeps the newest three while the pinned version is not cached", ctx do
    for v <- ~w(2.1.6 2.1.7 2.1.8 2.1.9), do: put!(ctx, "claude", v)
    age!(ctx)

    # Pinned back to a version that has to be fetched again.
    run!(ctx, pins: %{"claude" => "2.1.2"})

    assert versions(ctx, "claude") == ~w(2.1.7 2.1.8 2.1.9)
  end

  test "a stray file beside the manifest directories does not stop the object sweep", ctx do
    for v <- ~w(2.1.1 2.1.2 2.1.3 2.1.5), do: put!(ctx, "claude", v)
    File.write!(Path.join(ctx.root, "entries/README"), "not a CLI")
    age!(ctx)

    report = run!(ctx)

    assert report.objects_skipped == nil
    assert report.objects == 1
  end

  # The server's own call (`image prune`): default cache and set roots under the
  # image root, pins from settings, live runs from the database.
  test "run/0 prunes the image root's cache using the installation's pins", ctx do
    prior = Application.get_env(:archeto, :image_root)
    Application.put_env(:archeto, :image_root, ctx.tmp_dir)

    on_exit(fn ->
      Application.put_env(:archeto, :image_root, prior)
      Settings.set_worker_cli_versions(nil)
    end)

    assert Cache.root() == ctx.root
    {:ok, _} = Settings.set_worker_cli_versions(%{"codex" => "0.1.8"})
    for n <- 1..8, do: put!(ctx, "codex", "0.1.#{n}", shared: ["rg"])
    age!(ctx)
    write_set!(ctx, "aaaaaaaa", [{"codex", "0.1.1"}])
    live_run!(%{cli_set: "aaaaaaaa", provider: "codex", harness_version: "0.1.2"})

    assert {:ok, report} = Prune.run()

    assert versions(ctx, "codex") == ~w(0.1.1 0.1.2 0.1.6 0.1.7 0.1.8)
    assert length(report.versions) == 3
    assert report.objects == 3
  end

  test "waits for a store in progress", ctx do
    test = self()

    holder =
      Task.async(fn ->
        Cache.locked(ctx.root, fn ->
          send(test, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked
    prune = Task.async(fn -> run!(ctx) end)
    assert Task.yield(prune, 200) == nil

    send(holder.pid, :release)
    assert Task.await(holder) == :ok
    assert %{versions: []} = Task.await(prune, 10_000)
  end

  describe "Cache.put/6" do
    test "freshens an object it reuses, so a prune does not take it before the manifest", ctx do
      entry = put!(ctx, "claude", "2.1.1")
      path = Cache.object_path(entry, "claude")
      age!(ctx)
      before = File.stat!(path, time: :posix).mtime

      put!(ctx, "claude", "2.1.1")

      assert File.stat!(path, time: :posix).mtime > before
    end

    test "removes the temp file when a store fails", ctx do
      bytes = "claude-2.1.1-bytes"
      sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      # The object's path is a directory, so the rename onto it fails.
      File.mkdir_p!(Path.join([ctx.root, "objects", binary_part(sha, 0, 2), sha, "in-the-way"]))

      staged = Path.join(ctx.tmp_dir, "staged-fail")
      File.mkdir_p!(staged)
      File.write!(Path.join(staged, "claude"), bytes)

      assert {:error, {:cache_write, _}} =
               Cache.put(
                 "claude",
                 "2.1.1",
                 staged,
                 [{"claude", 0o755}],
                 %{source: "s", integrity: "i", main: "claude"},
                 root: ctx.root,
                 platform: "linux-x64"
               )

      assert Path.wildcard(Path.join(ctx.root, "objects/**/*.tmp*")) == []
    end
  end
end
