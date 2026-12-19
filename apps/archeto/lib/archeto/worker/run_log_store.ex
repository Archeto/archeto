defmodule Archeto.Worker.RunLogStore do
  @moduledoc """
  Run transcripts, prompts and the session-JSONL archive on the object store
  (K8S-10, bd-6847w4; design bd-1ox9yn §2 rows 7-8 and §4.2).

  `Archeto.Worker.OutputLog`, `PromptLog` and `SessionArchive` write under
  `output_log_root/0`, a directory on one node. Once `Archeto.Workers.OutputOffload`
  clears `worker_runs.output_lines` those files are the *only* copy of a run's
  record, so under Kubernetes (where the node and its disk are disposable) they
  also live in `Archeto.ObjectStore`. The local files stay the working copy and
  the read-through cache; the store is the durable one.

  ## When it is on

  `WARDMAST_RUN_LOG_STORE` is `auto` (default), `on` or `off`
  (`config :archeto, Archeto.Worker.RunLogStore, enabled: ...` for tests).
  `auto` means *on exactly when the object store is S3*: with the default
  `Local` backend nothing here writes a byte and every reader behaves as it did
  before K8S-10. `on` mirrors into the `Local` backend too (a dev/test aid; it
  doubles the bytes on disk).

  ## Keys

      runs/<run_id>/segments/<offset, 12 digits>   # live: a finished slice of the .log
      runs/<run_id>/transcript.log.gz              # at run end: the whole transcript
      runs/<run_id>/prompt.txt                     # composed prompt (+ nudges)
      runs/<run_id>/session.jsonl.gz               # SessionArchive, as written
      runs/<run_id>/session.db.gz                  # agy conversation db
      runs/<run_id>/subagents/<agent-*.gz>         # subagent transcripts

  ## Write path

  S3 objects are not appendable, so while a run is live the local `.log`
  (append-only) is shipped in **segments**: every `flush_interval_ms/0`
  (default 60 s, `WARDMAST_RUN_LOG_FLUSH_INTERVAL_SECONDS`)
  `Archeto.Worker.RunLogStore.Flusher` calls `flush_segment/2`, which uploads the
  complete lines written since the last flush as one object named by its start
  offset. A trailing partial line waits for the next slice. Naming by offset
  makes a retry idempotent, and the next offset is recoverable from the store
  (`store_offset/1`), so a restarted coordinator continues where the last one
  stopped.

  `finalize/1` runs when the run is written finished: it uploads the whole
  transcript gzipped, then the prompt and session archive, and only then
  deletes the now-redundant segments.

  ## Crash windows

    * Process or node dies mid-run: everything up to the last flushed segment is
      in the store, so **at most one flush interval of output is lost** — the
      unshipped tail. (A dying *worker* process is not even that: the Flusher
      monitors it and ships a last segment.)
    * Dies between the archive upload and the segment delete: both exist; reads
      prefer the archive and the segments are inert. `expire/2` removes them.
    * The local disk is lost and the run continues elsewhere:
      `restore_local/1` (called by `OutputLog.open/1`) rebuilds the local file
      from the flushed segments before appending resumes.
    * A run whose `finalize/1` never ran keeps its segments; `fetch_transcript/1`
      assembles them.

  ## OutputOffload

  With the store on, `Archeto.Workers.OutputOffload` clears `output_lines` only
  when `durable?/2` confirms the object in the store, not merely a local file.

  ## Redaction

  Nothing here redacts, because nothing here is a new source of bytes: the
  transcript lines were redacted when emitted, the prompt before `PromptLog`
  persisted it, and the session archive on ingest. The store therefore holds
  exactly what the local files hold — and, like them, is **secret-bearing**
  (`docs/session-archive.md`): restrict the bucket, and see `docs/object-store.md`
  for encryption and lifecycle guidance.

  ## Retention

  Default: keep forever. `WARDMAST_RUN_LOG_RETENTION_DAYS` (> 0) makes
  `sweep_retention/0` (run with the OutputOffload sweep) delete `runs/` objects
  older than that. An S3 lifecycle rule on the `runs/` prefix is the cheaper way
  to do the same; both are documented in `docs/object-store.md`.
  """

  require Logger

  alias Archeto.ObjectStore
  alias Archeto.ObjectStore.Config
  alias Archeto.Worker.{OutputLog, PromptLog, SessionArchive}
  alias Archeto.Worker.RunLogStore.Flusher

  @default_flush_ms 60_000
  @offset_digits 12

  # ---- configuration -------------------------------------------------------------

  @doc "True when run logs are mirrored to the object store (see the moduledoc)."
  @spec enabled?() :: boolean()
  def enabled? do
    case mode() do
      :on -> true
      :off -> false
      :auto -> match?({:ok, %Config{backend: :s3}}, config())
    end
  end

  @doc "Flush cadence for live segments, in milliseconds (default 60 s)."
  @spec flush_interval_ms() :: pos_integer()
  def flush_interval_ms do
    case Archeto.Env.get("WARDMAST_RUN_LOG_FLUSH_INTERVAL_SECONDS") do
      nil -> app(:flush_interval_ms) || @default_flush_ms
      raw -> parse_pos(raw, 1000) || @default_flush_ms
    end
  end

  @doc "Days to keep run objects in the store, or `nil` for forever (the default)."
  @spec retention_days() :: pos_integer() | nil
  def retention_days do
    case Archeto.Env.get("WARDMAST_RUN_LOG_RETENTION_DAYS") do
      nil -> app(:retention_days)
      raw -> parse_pos(raw, 1)
    end
  end

  defp mode do
    case Archeto.Env.get("WARDMAST_RUN_LOG_STORE") do
      nil -> app_mode(app(:enabled))
      raw -> raw |> String.trim() |> String.downcase() |> env_mode()
    end
  end

  defp env_mode(v) when v in ["on", "true", "1", "yes"], do: :on
  defp env_mode(v) when v in ["off", "false", "0", "no"], do: :off
  defp env_mode(_), do: :auto

  defp app_mode(true), do: :on
  defp app_mode(false), do: :off
  defp app_mode(_), do: :auto

  defp parse_pos(raw, multiplier) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n > 0 -> n * multiplier
      _ -> nil
    end
  end

  defp app(key), do: :archeto |> Application.get_env(__MODULE__, []) |> Keyword.get(key)

  defp config do
    case app(:object_store) do
      %Config{} = config -> {:ok, config}
      _ -> ObjectStore.config()
    end
  end

  # The test seam hands over a ready `%Config{}`; otherwise ObjectStore reads
  # the environment itself.
  defp store_opts do
    case app(:object_store) do
      %Config{} = config -> [config: config]
      _ -> []
    end
  end

  # ---- keys ------------------------------------------------------------------------

  @doc "Key of the live segment starting at byte `offset` of the run's `.log`."
  @spec segment_key(String.t(), non_neg_integer()) :: String.t()
  def segment_key(run_id, offset) do
    "#{segments_prefix(run_id)}#{offset |> Integer.to_string() |> String.pad_leading(@offset_digits, "0")}"
  end

  @doc "Key of the finished, gzipped transcript."
  @spec transcript_key(String.t()) :: String.t()
  def transcript_key(run_id), do: "runs/#{run_id}/transcript.log.gz"

  @doc "Key of the composed prompt."
  @spec prompt_key(String.t()) :: String.t()
  def prompt_key(run_id), do: "runs/#{run_id}/prompt.txt"

  @doc "Key of the gzipped session JSONL archive."
  @spec session_key(String.t()) :: String.t()
  def session_key(run_id), do: "runs/#{run_id}/session.jsonl.gz"

  @doc "Key of the gzipped agy conversation-db archive."
  @spec db_key(String.t()) :: String.t()
  def db_key(run_id), do: "runs/#{run_id}/session.db.gz"

  @doc "Key of one gzipped subagent archive (`agent-*.gz`)."
  @spec subagent_key(String.t(), String.t()) :: String.t()
  def subagent_key(run_id, name), do: "runs/#{run_id}/subagents/#{name}"

  defp segments_prefix(run_id), do: "runs/#{run_id}/segments/"

  # ---- live segments -------------------------------------------------------------

  @doc """
  Ship the complete lines of `<run_id>.log` after byte `offset` as one segment.

  `{:ok, new_offset, key}`; `{:ok, offset, nil}` when there is nothing new (or
  only a partial line). `{:error, :local_behind}` when the local file is
  shorter than `offset`.
  """
  @spec flush_segment(String.t(), non_neg_integer()) ::
          {:ok, non_neg_integer(), String.t() | nil} | {:error, term()}
  def flush_segment(run_id, offset) do
    path = OutputLog.path_for(run_id)

    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         :ok <- if(size < offset, do: {:error, :local_behind}, else: :ok) do
      if size == offset, do: {:ok, offset, nil}, else: ship_slice(run_id, path, offset, size)
    else
      {:error, :enoent} -> {:ok, offset, nil}
      {:error, _} = err -> err
    end
  end

  defp ship_slice(run_id, path, offset, size) do
    with {:ok, data} <- pread(path, offset, size - offset),
         {:ok, cut} <- complete_lines(data) do
      slice = binary_part(data, 0, cut)
      key = segment_key(run_id, offset)

      case ObjectStore.put(key, slice, store_opts()) do
        :ok -> {:ok, offset + cut, key}
        {:error, _} = err -> err
      end
    else
      :none -> {:ok, offset, nil}
      {:error, _} = err -> err
    end
  end

  defp pread(path, offset, len) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          case :file.pread(fd, offset, len) do
            {:ok, data} -> {:ok, data}
            :eof -> {:ok, ""}
            {:error, _} = err -> err
          end
        after
          File.close(fd)
        end

      {:error, _} = err ->
        err
    end
  end

  # Length of the longest prefix ending in a newline.
  defp complete_lines(data) do
    case :binary.matches(data, "\n") do
      [] ->
        :none

      matches ->
        {pos, 1} = List.last(matches)
        {:ok, pos + 1}
    end
  end

  @doc "Where the next segment should start: the end of the contiguous stored segments."
  @spec store_offset(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def store_offset(run_id) do
    with {:ok, segments} <- contiguous_segments(run_id) do
      {:ok, segments |> List.last() |> then(&if(&1, do: &1.offset + &1.size, else: 0))}
    end
  end

  defp contiguous_segments(run_id) do
    with {:ok, entries} <- ObjectStore.list(segments_prefix(run_id), store_opts()) do
      segments =
        entries
        |> Enum.flat_map(fn %{key: key, size: size} ->
          case Integer.parse(Path.basename(key)) do
            {offset, ""} -> [%{key: key, offset: offset, size: size}]
            _ -> []
          end
        end)
        |> Enum.sort_by(& &1.offset)

      {:ok, take_contiguous(segments, 0, [])}
    end
  end

  defp take_contiguous([%{offset: o} = seg | rest], o, acc),
    do: take_contiguous(rest, o + seg.size, [seg | acc])

  defp take_contiguous(_rest, _expected, acc), do: Enum.reverse(acc)

  defp assemble_segments(run_id) do
    with {:ok, segments} <- contiguous_segments(run_id) do
      segments
      |> Enum.reduce_while({:ok, []}, fn %{key: key}, {:ok, acc} ->
        case ObjectStore.get(key, store_opts()) do
          {:ok, data} -> {:cont, {:ok, [acc, data]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, []} -> {:error, :not_found}
        {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
        err -> err
      end
    end
  end

  @doc """
  Rebuild the local `.log` from the flushed segments when the local file is
  missing or shorter than what the store holds (a rescheduled pod, a wiped
  disk), so that appending continues the same transcript. Best-effort.
  """
  @spec restore_local(String.t()) :: :ok
  def restore_local(run_id) do
    if enabled?() do
      path = OutputLog.path_for(run_id)

      local =
        case File.stat(path) do
          {:ok, %File.Stat{size: size}} -> size
          _ -> 0
        end

      with {:ok, stored} when stored > local <- store_offset(run_id),
           {:ok, data} <- assemble_segments(run_id) do
        write_cache(path, data)
      end
    end

    :ok
  rescue
    e ->
      Logger.warning("RunLogStore.restore_local #{run_id}: #{Exception.message(e)}")
      :ok
  end

  # ---- run end ---------------------------------------------------------------------

  @doc """
  Upload the finished run: the whole transcript (gzipped), the prompt and the
  session archive, then delete the live segments. Idempotent; a no-op when the
  store is off. `:ok`, or `{:error, [{step, reason}]}` when a step failed (the
  rest still ran, and the segments are kept unless the transcript uploaded).
  """
  @spec finalize(String.t()) :: :ok | {:error, [{atom(), term()}]}
  def finalize(run_id) when is_binary(run_id) and run_id != "" do
    if enabled?() do
      Flusher.unregister(run_id)

      [
        transcript: fn -> upload_transcript(run_id) end,
        prompt: fn -> sync_prompt(run_id) end,
        session: fn -> upload_session(run_id) end
      ]
      |> Enum.flat_map(fn {step, fun} ->
        case safely(fun) do
          :ok ->
            []

          {:error, reason} ->
            Logger.warning("RunLogStore.finalize #{run_id} #{step}: #{inspect(reason)}")
            [{step, reason}]
        end
      end)
      |> case do
        [] -> :ok
        errors -> {:error, errors}
      end
    else
      :ok
    end
  end

  def finalize(_), do: :ok

  @doc """
  One-shot upload of the finished runs already on disk (K8S-17, the server move to a
  cluster): every `<run_id>.log` under `root` (the output-log root, which is also where
  `finalize/1` reads the prompt and the session archive) whose transcript is not yet
  in the store goes through `finalize/1`. Idempotent: a run whose transcript is stored
  is skipped, so re-running converges. Returns `{:error, :disabled}` while the store
  is off, since nothing would be uploaded. Touches no database.

      bin/archeto eval 'Archeto.Release.migrate_run_logs()'
  """
  @spec migrate(String.t()) ::
          {:ok,
           %{copied: non_neg_integer(), skipped: non_neg_integer(), failed: non_neg_integer()}}
          | {:error, :disabled}
  def migrate(root \\ OutputLog.root()) do
    if enabled?() do
      totals =
        root
        |> Path.join("*.log")
        |> Path.wildcard()
        |> Enum.map(&Path.basename(&1, ".log"))
        |> Enum.reduce(%{copied: 0, skipped: 0, failed: 0}, fn run_id, acc ->
          cond do
            stored?(transcript_key(run_id)) -> Map.update!(acc, :skipped, &(&1 + 1))
            finalize(run_id) == :ok -> Map.update!(acc, :copied, &(&1 + 1))
            true -> Map.update!(acc, :failed, &(&1 + 1))
          end
        end)

      {:ok, totals}
    else
      {:error, :disabled}
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp upload_transcript(run_id) do
    local =
      case File.read(OutputLog.path_for(run_id)) do
        {:ok, data} -> data
        {:error, _} -> ""
      end

    stored =
      case assemble_segments(run_id) do
        {:ok, data} -> data
        _ -> ""
      end

    # Whichever side holds more of the (append-only) transcript is the truth.
    data = if byte_size(stored) > byte_size(local), do: stored, else: local

    if data == "" do
      :ok
    else
      with :ok <- ObjectStore.put(transcript_key(run_id), :zlib.gzip(data), store_opts()) do
        delete_segments(run_id)
      end
    end
  end

  defp delete_segments(run_id) do
    with {:ok, entries} <- ObjectStore.list(segments_prefix(run_id), store_opts()) do
      Enum.each(entries, &ObjectStore.delete(&1.key, store_opts()))
    end

    :ok
  end

  @doc "Upload the run's prompt file if there is one. Best-effort; `:ok` when absent."
  @spec sync_prompt(String.t()) :: :ok | {:error, term()}
  def sync_prompt(run_id) do
    case File.read(PromptLog.path_for(run_id)) do
      {:ok, content} -> ObjectStore.put(prompt_key(run_id), content, store_opts())
      {:error, :enoent} -> :ok
      {:error, _} = err -> err
    end
  end

  defp upload_session(run_id) do
    singles = [
      {SessionArchive.path_for(run_id), session_key(run_id)},
      {SessionArchive.db_path_for(run_id), db_key(run_id)}
    ]

    subagents =
      run_id
      |> SessionArchive.subagents_dir_for()
      |> Path.join("*")
      |> Path.wildcard()
      |> Enum.map(&{&1, subagent_key(run_id, Path.basename(&1))})

    Enum.reduce_while(singles ++ subagents, :ok, fn {path, key}, :ok ->
      case upload_file(path, key) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp upload_file(path, key) do
    case File.read(path) do
      {:ok, bytes} -> ObjectStore.put(key, bytes, store_opts())
      {:error, :enoent} -> :ok
      {:error, :eisdir} -> :ok
      {:error, _} = err -> err
    end
  end

  # ---- read fallback ---------------------------------------------------------------

  @doc """
  The transcript from the store: the finished archive, else the assembled live
  segments. `{:ok, binary, :final | :segments}` or `{:error, :not_found}`.
  """
  @spec fetch_transcript(String.t()) ::
          {:ok, binary(), :final | :segments} | {:error, term()}
  def fetch_transcript(run_id) do
    case ObjectStore.get(transcript_key(run_id), store_opts()) do
      {:ok, gz} ->
        {:ok, :zlib.gunzip(gz), :final}

      {:error, :not_found} ->
        with {:ok, data} <- assemble_segments(run_id), do: {:ok, data, :segments}

      {:error, _} = err ->
        err
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "The stored prompt, or `{:error, :not_found}`."
  @spec fetch_prompt(String.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_prompt(run_id), do: ObjectStore.get(prompt_key(run_id), store_opts())

  @doc "The stored (still gzipped) session archive: `:jsonl` or `:db`."
  @spec fetch_session(String.t(), :jsonl | :db) :: {:ok, binary()} | {:error, term()}
  def fetch_session(run_id, :jsonl), do: ObjectStore.get(session_key(run_id), store_opts())
  def fetch_session(run_id, :db), do: ObjectStore.get(db_key(run_id), store_opts())

  @doc """
  Write `bytes` to `path` as the local read-through cache: atomic, owner-only
  (these files are secret-bearing). Best-effort; returns `:ok` or the error.
  """
  @spec write_cache(String.t(), binary()) :: :ok | {:error, term()}
  def write_cache(path, bytes) do
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, bytes),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = err ->
        _ = File.rm(tmp)
        err
    end
  end

  @doc """
  Whether the run's `:transcript` or `:session` archive is confirmed in the
  store (a `HEAD`, not a local file) — what OutputOffload requires before it
  clears the database copy.
  """
  @spec durable?(:transcript | :session, String.t()) :: boolean()
  def durable?(:transcript, run_id), do: stored?(transcript_key(run_id))

  def durable?(:session, run_id),
    do: stored?(session_key(run_id)) or stored?(db_key(run_id))

  @doc "True when `key` exists in the store (errors read as absent)."
  @spec stored?(String.t()) :: boolean()
  def stored?(key), do: match?({:ok, _}, ObjectStore.head(key, store_opts()))

  # ---- retention -------------------------------------------------------------------

  @doc """
  Delete `runs/` objects last modified more than `days` ago. Options: `:now`.
  `{:ok, %{scanned: n, deleted: n}}`.
  """
  @spec expire(pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def expire(days, opts \\ []) when is_integer(days) and days > 0 do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    cutoff = DateTime.add(now, -days * 86_400, :second)

    with {:ok, entries} <- ObjectStore.list("runs/", store_opts()) do
      stale =
        Enum.filter(entries, fn
          %{last_modified: %DateTime{} = at} -> DateTime.compare(at, cutoff) == :lt
          _ -> false
        end)

      deleted = Enum.count(stale, &(ObjectStore.delete(&1.key, store_opts()) == :ok))
      {:ok, %{scanned: length(entries), deleted: deleted}}
    end
  end

  @doc """
  Apply the configured retention. `:disabled` (the default: keep) when
  `retention_days/0` is unset or the store is off.
  """
  @spec sweep_retention() :: :disabled | {:ok, map()} | {:error, term()}
  def sweep_retention do
    case retention_days() do
      days when is_integer(days) -> if enabled?(), do: expire(days), else: :disabled
      _ -> :disabled
    end
  end
end
