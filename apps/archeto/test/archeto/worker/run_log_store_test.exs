defmodule Archeto.Worker.RunLogStoreTest do
  # K8S-10 (bd-6847w4): run transcripts, prompts and the session-JSONL archive
  # on the object store. async: false — swaps the :output_log_root and the
  # RunLogStore application env.
  use ExUnit.Case, async: false

  alias Archeto.ObjectStore
  alias Archeto.ObjectStore.Config
  alias Archeto.Worker.{OutputLog, PromptLog, RunLogStore, SessionArchive}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    log_root = Path.join(dir, "logs")
    store_root = Path.join(dir, "store")
    {:ok, config} = Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => store_root})

    prev_root = Application.get_env(:archeto, :output_log_root)
    prev_store = Application.get_env(:archeto, RunLogStore)
    Application.put_env(:archeto, :output_log_root, log_root)
    Application.put_env(:archeto, RunLogStore, enabled: true, object_store: config)

    on_exit(fn ->
      if prev_root,
        do: Application.put_env(:archeto, :output_log_root, prev_root),
        else: Application.delete_env(:archeto, :output_log_root)

      if prev_store,
        do: Application.put_env(:archeto, RunLogStore, prev_store),
        else: Application.delete_env(:archeto, RunLogStore)
    end)

    %{
      run_id: "run-#{System.unique_integer([:positive])}",
      opts: [config: config],
      log_root: log_root,
      config: config
    }
  end

  defp keys(prefix, opts) do
    {:ok, entries} = ObjectStore.list(prefix, opts)
    Enum.map(entries, & &1.key)
  end

  describe "enabled?/0" do
    test "off on the Local backend by default (local behaviour unchanged)", %{config: config} do
      Application.put_env(:archeto, RunLogStore, object_store: config)
      refute RunLogStore.enabled?()
    end

    test "auto turns on for an S3 backend", %{} do
      {:ok, s3} =
        Config.from_env(%{
          "WARDMAST_OBJECT_STORE" => "s3",
          "WARDMAST_OBJECT_STORE_BUCKET" => "b",
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID" => "id",
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => "secret"
        })

      Application.put_env(:archeto, RunLogStore, object_store: s3)
      assert RunLogStore.enabled?()

      Application.put_env(:archeto, RunLogStore, object_store: s3, enabled: false)
      refute RunLogStore.enabled?()
    end
  end

  describe "flush_segment/2" do
    test "ships the complete lines since the offset as one segment", %{
      run_id: run_id,
      opts: opts
    } do
      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "one")
      OutputLog.append(h, "two")

      assert {:ok, 8, key} = RunLogStore.flush_segment(run_id, 0)
      assert key == RunLogStore.segment_key(run_id, 0)
      assert {:ok, "one\ntwo\n"} = ObjectStore.get(key, opts)

      OutputLog.append(h, "three")
      assert {:ok, 14, key2} = RunLogStore.flush_segment(run_id, 8)
      assert key2 == RunLogStore.segment_key(run_id, 8)
      assert {:ok, "three\n"} = ObjectStore.get(key2, opts)
      OutputLog.close(h)
    end

    test "nothing new is a no-op and a trailing partial line stays local", %{run_id: run_id} do
      File.mkdir_p!(Path.dirname(OutputLog.path_for(run_id)))
      File.write!(OutputLog.path_for(run_id), "done line\nhalf wri")

      assert {:ok, 10, _key} = RunLogStore.flush_segment(run_id, 0)
      assert {:ok, 10, nil} = RunLogStore.flush_segment(run_id, 10)
    end

    test "store_offset/1 resumes after the contiguous segments", %{run_id: run_id} do
      File.mkdir_p!(Path.dirname(OutputLog.path_for(run_id)))
      File.write!(OutputLog.path_for(run_id), "aaa\n")
      {:ok, 4, _} = RunLogStore.flush_segment(run_id, 0)
      File.write!(OutputLog.path_for(run_id), "aaa\nbb\n")
      {:ok, 7, _} = RunLogStore.flush_segment(run_id, 4)

      assert {:ok, 7} = RunLogStore.store_offset(run_id)
      assert {:ok, 0} = RunLogStore.store_offset("never-ran")
    end
  end

  describe "production wiring" do
    test "OutputLog.open registers the run with the supervised Flusher, which ships it", %{
      run_id: run_id,
      opts: opts
    } do
      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "live line")

      assert :ok = RunLogStore.Flusher.flush_all()

      assert {:ok, "live line\n"} = ObjectStore.get(RunLogStore.segment_key(run_id, 0), opts)
      OutputLog.close(h)
      assert :ok = RunLogStore.finalize(run_id)
      assert keys("runs/#{run_id}/segments/", opts) == []
    end
  end

  describe "crash mid-run" do
    test "loses at most the one unflushed segment; a cold node still reads the rest", %{
      run_id: run_id,
      log_root: log_root
    } do
      {:ok, h} = OutputLog.open(run_id)
      for l <- ~w(a1 a2), do: OutputLog.append(h, l)
      {:ok, off1, _} = RunLogStore.flush_segment(run_id, 0)
      for l <- ~w(b1 b2), do: OutputLog.append(h, l)
      {:ok, _off2, _} = RunLogStore.flush_segment(run_id, off1)
      # The third segment is written locally but the process dies before it ships.
      for l <- ~w(c1 c2), do: OutputLog.append(h, l)

      # The node and its local disk are gone: read from an empty cache.
      File.rm_rf!(log_root)

      assert {:ok, ["a1", "a2", "b1", "b2"]} = OutputLog.read_lines(run_id)
    end

    test "re-opening on an empty local disk restores the flushed prefix and continues", %{
      run_id: run_id,
      log_root: log_root
    } do
      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "before")
      {:ok, _, _} = RunLogStore.flush_segment(run_id, 0)
      OutputLog.close(h)
      File.rm_rf!(log_root)

      {:ok, h2} = OutputLog.open(run_id)
      OutputLog.append(h2, "after")
      OutputLog.close(h2)

      assert {:ok, ["before", "after"]} = OutputLog.read_lines(run_id)
      assert {:ok, 7} = RunLogStore.store_offset(run_id)
      assert {:ok, 13, _} = RunLogStore.flush_segment(run_id, 7)
    end
  end

  describe "migrate/1 (the one-shot upload of finished transcripts, K8S-17)" do
    test "uploads every local transcript, skips those already stored, and converges", %{
      log_root: log_root,
      opts: opts
    } do
      for id <- ~w(run-a run-b) do
        {:ok, h} = OutputLog.open(id)
        OutputLog.append(h, "hello #{id}")
        OutputLog.close(h)
        :ok = PromptLog.write(id, "prompt #{id}")
      end

      assert {:ok, %{copied: 2, skipped: 0, failed: 0}} = RunLogStore.migrate(log_root)

      assert {:ok, body} = ObjectStore.get(RunLogStore.transcript_key("run-a"), opts)
      assert :zlib.gunzip(body) == "hello run-a\n"
      assert {:ok, "prompt run-b"} = ObjectStore.get(RunLogStore.prompt_key("run-b"), opts)

      assert {:ok, %{copied: 0, skipped: 2, failed: 0}} = RunLogStore.migrate(log_root)
    end

    test "an empty or missing root copies nothing", %{log_root: log_root} do
      assert {:ok, %{copied: 0, skipped: 0, failed: 0}} = RunLogStore.migrate(log_root)
    end

    test "is refused while the store is off (nothing would be uploaded)", %{
      log_root: log_root,
      config: config
    } do
      Application.put_env(:archeto, RunLogStore, object_store: config, enabled: false)
      assert {:error, :disabled} = RunLogStore.migrate(log_root)
    end
  end

  describe "finalize/1 and the read fallback" do
    test "uploads the gzipped transcript, the prompt and the session archive", %{
      run_id: run_id,
      opts: opts
    } do
      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "line 1")
      {:ok, _, _} = RunLogStore.flush_segment(run_id, 0)
      OutputLog.append(h, "line 2")
      OutputLog.close(h)
      :ok = PromptLog.write(run_id, "the prompt")
      gz = :zlib.gzip("{\"type\":\"user\"}\n")
      File.write!(SessionArchive.path_for(run_id), gz)

      assert :ok = RunLogStore.finalize(run_id)

      assert {:ok, body} = ObjectStore.get(RunLogStore.transcript_key(run_id), opts)
      assert :zlib.gunzip(body) == "line 1\nline 2\n"
      assert {:ok, "the prompt"} = ObjectStore.get(RunLogStore.prompt_key(run_id), opts)
      assert {:ok, ^gz} = ObjectStore.get(RunLogStore.session_key(run_id), opts)
      # The segments are superseded by the archive.
      assert keys("runs/#{run_id}/segments/", opts) == []
      assert RunLogStore.durable?(:transcript, run_id)
    end

    test "a finished run reads from the store with an empty local cache, then caches", %{
      run_id: run_id,
      log_root: log_root
    } do
      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "only line")
      OutputLog.close(h)
      :ok = PromptLog.write(run_id, "p")
      File.write!(SessionArchive.path_for(run_id), :zlib.gzip("s1\ns2\n"))
      :ok = RunLogStore.finalize(run_id)

      File.rm_rf!(log_root)
      refute File.exists?(OutputLog.path_for(run_id))

      assert {:ok, ["only line"]} = OutputLog.read_lines(run_id)
      assert {:ok, ["only line"]} = OutputLog.tail_lines(run_id, 1)
      assert {:ok, "p"} = PromptLog.read(run_id)
      assert SessionArchive.archived?(run_id)
      assert {:ok, "s1\ns2\n"} = SessionArchive.read(run_id)

      # Read-through cache: the dashboard's next read is local.
      assert File.regular?(OutputLog.path_for(run_id))
      assert File.regular?(PromptLog.path_for(run_id))
      assert File.regular?(SessionArchive.path_for(run_id))
    end

    test "exists?/1 and the serializer agree with read_lines on an empty local cache", %{
      run_id: run_id,
      log_root: log_root
    } do
      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "a")
      OutputLog.append(h, "b")
      OutputLog.close(h)
      :ok = RunLogStore.finalize(run_id)
      File.rm_rf!(log_root)

      assert OutputLog.exists?(run_id)
      refute OutputLog.exists?("never-#{run_id}")

      entry = Archeto.Workers.Serializer.run_log_entry(%Archeto.Workers.Run{id: run_id})
      assert entry.transcript_exists
      assert entry.line_count == 2
    end

    test "PromptLog.append/2 extends the stored prompt when the local file is gone", %{
      run_id: run_id,
      log_root: log_root
    } do
      :ok = PromptLog.write(run_id, "first")
      :ok = RunLogStore.finalize(run_id)
      File.rm_rf!(log_root)

      assert :ok = PromptLog.append(run_id, "nudge")
      assert {:ok, text} = PromptLog.read(run_id)
      assert text == "first\n\n--- continued ---\n\nnudge"
    end

    test "a run that was never stored is still :enoent", %{run_id: run_id} do
      assert {:error, :enoent} = OutputLog.read_lines(run_id)
      assert {:error, :enoent} = PromptLog.read(run_id)
      assert {:error, :enoent} = SessionArchive.read(run_id)
      refute SessionArchive.archived?(run_id)
    end
  end

  describe "local backend unchanged" do
    test "with the store off nothing reaches the object store", %{
      run_id: run_id,
      opts: opts,
      config: config
    } do
      Application.put_env(:archeto, RunLogStore, enabled: false, object_store: config)

      {:ok, h} = OutputLog.open(run_id)
      OutputLog.append(h, "x")
      OutputLog.close(h)
      :ok = PromptLog.write(run_id, "p")

      assert :ok = RunLogStore.finalize(run_id)
      assert {:ok, ["x"]} = OutputLog.read_lines(run_id)
      assert keys("", opts) == []

      File.rm_rf!(Path.dirname(OutputLog.path_for(run_id)))
      assert {:error, :enoent} = OutputLog.read_lines(run_id)
    end
  end

  describe "expire/1 (retention)" do
    test "removes run objects older than the window and keeps newer ones", %{
      run_id: run_id,
      opts: opts
    } do
      :ok = ObjectStore.put(RunLogStore.transcript_key(run_id), "old", opts)
      :ok = ObjectStore.put(RunLogStore.prompt_key(run_id), "old", opts)

      assert {:ok, %{deleted: 0}} = RunLogStore.expire(30)
      assert length(keys("runs/", opts)) == 2

      future = DateTime.add(DateTime.utc_now(), 31 * 86_400, :second)
      assert {:ok, %{deleted: 2}} = RunLogStore.expire(30, now: future)
      assert keys("runs/", opts) == []
    end

    test "retention is off (keep) unless configured" do
      assert RunLogStore.retention_days() == nil
    end
  end
end
