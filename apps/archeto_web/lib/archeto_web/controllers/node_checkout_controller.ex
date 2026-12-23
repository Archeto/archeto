defmodule ArchetoWeb.NodeCheckoutController do
  @moduledoc """
  Checkout sync over HTTPS (`docs/design/remote-workers.md` §9), behind
  `ArchetoWeb.Plugs.NodeAuth`:

    * `GET /nodes/runs/:run/seed.bundle?have=<sha>,<sha>` — the (thin) seed bundle
      for the run (`Archeto.Nodes.Checkout.seed_bundle/2`).
    * `PUT /nodes/runs/:run/checkout` — the snapshot bundle, with a
      `Content-Length` (cap `Archeto.Nodes.Checkout.max_bytes/0`, 256 MiB). The body
      is streamed to a private scratch file and ingested through the quarantine
      (`Archeto.Nodes.Checkout.ingest/2`); nothing a node sends reaches the home
      clone before that has passed. When the run's checkout context names its
      ticket and repo (K8S-12), the ingest, and a seed that checkpoints uncommitted
      work, mirror the home clone to the object store (`Archeto.Nodes.HomeBundles`)
      before answering.
    * `PUT /nodes/runs/:run/transcripts` — a tar of the run's session JSONL, extracted
      into the run's config dir by the sanitising extractor
      (`Archeto.Nodes.Transcripts`, §7.6).
    * `GET /nodes/runs/:run/session` — the other direction (bd-4ic681): the
      transcript of the session a `--resume` run continues, which
      `Archeto.Worker.ContainerSpawn.remote_spec/3` seeded, redacted, into the run's
      config dir and named in its checkout context (`:session`).
    * `GET /nodes/runs/:run/references/:name` (bd-yonpn9) — the tar.gz of one of the
      run's read-only reference mounts (`Archeto.Worker.ReferenceArchive`), packed from
      the directory the primary built. Served only to the node whose session holds the
      run, and only for a name pinned for that run
      (`Archeto.Nodes.Session.reference_dir/3`).

  All are authorized the same way: the run must be one **this node's session
  holds** (`Archeto.Nodes.Session.checkout_context/2`), so a node can neither read
  nor write another node's run, and the path it names is a run id, never a path.
  Every other answer is a `404`. The two upload endpoints (`checkout`, `transcripts`) also
  take a **cluster** node's snapshotter upload for a run whose live row names that node but
  whose stream this session lost in a primary restart (`Archeto.Nodes.Salvage`, bd-zeyh6x).
  """

  use ArchetoWeb, :controller

  alias Archeto.NodeAgent.ReferenceSpec
  alias Archeto.Nodes.{Agent, Checkout, Registry, Salvage, Session, Transcripts}
  alias Archeto.Worker.ReferenceArchive

  require Logger

  @run_re ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/
  @sha_re ~r/\A[0-9a-f]{40,64}\z/
  @max_have 64
  @chunk 1_048_576

  # ---- seed ------------------------------------------------------------------------

  def seed(conn, %{"run" => run} = params) do
    case authorize(conn, run) do
      {:ok, _pid, ctx} -> seed_run(conn, run, ctx, have(params))
      :error -> error(conn, 404, "Not found")
    end
  end

  # Every scratch path is `<data_home>/node-checkout/<kind>-<run>-<n>`: `run` matched
  # `@run_re` (letters, digits, `-`, `_`) in `authorize/2` and `<n>` is a unique
  # integer, so the request chooses no directory component.
  # sobelow_skip ["Traversal.FileModule"]
  defp seed_run(conn, run, ctx, have) do
    File.mkdir_p!(scratch())
    dest = Path.join(scratch(), "seed-#{run}-#{System.unique_integer([:positive])}.bundle")

    result =
      Checkout.seed_bundle(ctx.home,
        run: run,
        branch: ctx.branch,
        base: ctx.base,
        have: have,
        seeded_paths: Map.get(ctx, :seeded_paths) || [],
        ticket: Map.get(ctx, :ticket),
        repo: Map.get(ctx, :repo),
        dest: dest
      )

    send_seed(conn, result, dest)
  end

  # `path` is the scratch file this request created; the request named no path.
  # sobelow_skip ["Traversal.SendFile", "Traversal.FileModule"]
  defp send_seed(conn, {:ok, %{path: path, thin?: thin?}}, dest) do
    conn
    |> put_resp_content_type("application/x-git-bundle")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-bundle-thin", to_string(thin?))
    |> send_file(200, path)
  after
    File.rm(dest)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp send_seed(conn, {:error, reason}, dest) do
    File.rm(dest)
    reject(conn, reason)
  end

  defp have(%{"have" => have}) when is_binary(have) do
    have
    |> String.split(",", trim: true)
    |> Enum.filter(&Regex.match?(@sha_re, &1))
    |> Enum.take(@max_have)
  end

  defp have(_params), do: []

  # ---- session (bd-4ic681) ------------------------------------------------------------

  # The transcript of the session a `--resume` run continues: seeded, redacted, into
  # the run's config dir by `ContainerSpawn.remote_spec/3`, and named by the run's
  # checkout context. The request names a run, never a path.
  def session(conn, %{"run" => run}) do
    case authorize(conn, run) do
      {:ok, _pid, %{config_dir: dir, session: rel}} when is_binary(dir) and is_binary(rel) ->
        send_session(conn, Path.join(dir, rel))

      {:ok, _pid, _ctx} ->
        error(conn, 404, "This run resumes no session")

      :error ->
        error(conn, 404, "Not found")
    end
  end

  # `path` is the run's config dir and the session path its own spawn chose. A link
  # there is not followed: only a regular file is served.
  # sobelow_skip ["Traversal.SendFile", "Traversal.FileModule"]
  defp send_session(conn, path) do
    if match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)) do
      conn
      |> put_resp_content_type("application/x-ndjson")
      |> put_resp_header("cache-control", "no-store")
      |> send_file(200, path)
    else
      error(conn, 404, "This run's session transcript is gone")
    end
  end

  # ---- references (bd-yonpn9) --------------------------------------------------------

  # The request names a run and a mount; the directory is the one the primary's own
  # spawn handed the session for that name, never a path from the request.
  def reference(conn, %{"run" => run, "name" => name}) do
    case reference_dir(conn, run, name) do
      {:ok, dir} -> send_reference(conn, run, dir)
      :error -> error(conn, 404, "Not found")
    end
  end

  # The scratch path is the run id (`@run_re`) and a unique integer; `dir` is the
  # primary's own.
  # sobelow_skip ["Traversal.SendFile", "Traversal.FileModule"]
  defp send_reference(conn, run, dir) do
    File.mkdir_p!(scratch())
    dest = Path.join(scratch(), "ref-#{run}-#{System.unique_integer([:positive])}.tar.gz")

    try do
      case ReferenceArchive.pack(dir, dest) do
        :ok ->
          conn
          |> put_resp_content_type("application/gzip")
          |> put_resp_header("cache-control", "no-store")
          |> send_file(200, dest)

        {:error, :no_tree} ->
          error(conn, 404, "This run's reference mount is gone")

        {:error, reason} ->
          Logger.error("node reference for run #{run} could not be packed: #{inspect(reason)}")
          error(conn, 500, "The reference could not be packed")
      end
    after
      File.rm(dest)
    end
  end

  defp reference_dir(conn, run, name) do
    node = conn.assigns[:current_node]

    with true <- is_binary(run) and Regex.match?(@run_re, run),
         true <- ReferenceSpec.name?(name),
         true <- not is_nil(node),
         pid when is_pid(pid) <- Registry.lookup(node.id) do
      Session.reference_dir(pid, run, name)
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  # ---- checkout --------------------------------------------------------------------

  def checkout(conn, %{"run" => run}), do: upload(conn, run, :checkout)
  def transcripts(conn, %{"run" => run}), do: upload(conn, run, :transcripts)

  defp upload(conn, run, kind) do
    case authorize_upload(conn, run) do
      # A reviewer's clone is read-only (bd-cgdhlu): it has no work to hand back.
      {:ok, _pid, %{read_only?: true}} when kind == :checkout ->
        error(conn, 403, "This run's checkout is read-only")

      {:ok, pid, ctx} ->
        checked_upload(conn, pid, run, ctx, kind)

      :error ->
        error(conn, 404, "Not found")
    end
  end

  defp checked_upload(conn, pid, run, ctx, kind) do
    cap = Checkout.max_bytes()

    case declared_length(conn) do
      :missing -> error(conn, 411, "Content-Length is required")
      length when length > cap -> too_large(conn, pid, run, kind, cap, length)
      _length -> locked_ingest(conn, pid, run, ctx, cap, kind)
    end
  end

  defp too_large(conn, pid, run, kind, cap, length) do
    if kind == :checkout, do: Session.checkout_done(pid, run, {:error, {:too_large, length}})
    error(conn, 413, "Bundle exceeds the #{cap} byte cap")
  end

  # One ingest per run at a time: they change the same home clone.
  defp locked_ingest(conn, pid, run, ctx, cap, kind) do
    lock = {{__MODULE__, run, kind}, self()}

    case :global.trans(lock, fn -> ingest(conn, pid, run, ctx, cap, kind) end, [node()], 0) do
      :aborted -> error(conn, 409, "A checkout for this run is already being ingested")
      conn -> conn
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp ingest(conn, pid, run, ctx, cap, kind) do
    File.mkdir_p!(scratch())
    upload = Path.join(scratch(), "up-#{run}-#{System.unique_integer([:positive])}.bundle")

    try do
      case receive_body(conn, upload, cap) do
        {:ok, conn} ->
          ingest_file(conn, pid, run, ctx, upload, kind)

        {:error, :too_large, conn} ->
          if kind == :checkout, do: Session.checkout_done(pid, run, {:error, {:too_large, cap}})
          error(conn, 413, "Bundle exceeds the #{cap} byte cap")

        {:error, reason, conn} ->
          error(conn, 400, "Upload failed: #{inspect(reason)}")
      end
    after
      File.rm(upload)
    end
  end

  defp ingest_file(conn, _pid, _run, %{config_dir: dir}, upload, :transcripts)
       when is_binary(dir) do
    case Transcripts.extract(upload, dir) do
      {:ok, result} -> json(conn, result)
      {:error, reason} -> reject(conn, reason)
    end
  end

  defp ingest_file(conn, _pid, _run, _ctx, _upload, :transcripts),
    do: error(conn, 409, "This run has no config dir to extract transcripts into")

  defp ingest_file(conn, pid, run, ctx, upload, :checkout) do
    ctx =
      ctx
      |> Map.take([:home, :branch, :base, :seeded_paths, :ticket, :repo])
      |> Map.merge(%{run: run, scratch: scratch()})

    case Checkout.ingest(upload, ctx) do
      {:ok, result} ->
        Session.checkout_done(pid, run, {:ok, result})
        json(conn, Map.take(result, [:head, :snapshot, :status_hash, :filtered]))

      {:error, reason} ->
        Logger.warning(
          "node checkout for run #{run} rejected: #{inspect(reason, limit: 5, printable_limit: 300)}"
        )

        Session.checkout_done(pid, run, {:error, reason})
        reject(conn, reason)
    end
  end

  defp declared_length(conn) do
    with [value | _] <- get_req_header(conn, "content-length"),
         {length, ""} when length >= 0 <- Integer.parse(value) do
      length
    else
      _ -> :missing
    end
  end

  # Stream to `path`, refusing past `cap` however much the request declared.
  # sobelow_skip ["Traversal.FileModule"]
  defp receive_body(conn, path, cap) do
    file = File.open!(path, [:write, :binary])

    try do
      read_loop(conn, file, 0, cap)
    after
      File.close(file)
    end
  end

  defp read_loop(conn, file, total, cap) do
    case Plug.Conn.read_body(conn, length: @chunk, read_length: @chunk, read_timeout: 60_000) do
      {:ok, data, conn} -> write(conn, file, data, total, cap, :done)
      {:more, data, conn} -> write(conn, file, data, total, cap, :more)
      {:error, reason} -> {:error, reason, conn}
    end
  end

  defp write(conn, _file, data, total, cap, _mode) when total + byte_size(data) > cap,
    do: {:error, :too_large, conn}

  defp write(conn, file, data, total, cap, mode) do
    :ok = IO.binwrite(file, data)

    case mode do
      :done -> {:ok, conn}
      :more -> read_loop(conn, file, total + byte_size(data), cap)
    end
  end

  # ---- shared ----------------------------------------------------------------------

  # The two upload endpoints also take a cluster node's snapshotter upload for a run the session
  # holds no stream for (a restarted primary): `Archeto.Nodes.Salvage` (bd-zeyh6x). The seed and
  # session reads do not.
  defp authorize_upload(conn, run) do
    case authorize(conn, run) do
      {:ok, _pid, _ctx} = ok -> ok
      :error -> salvage(conn, run)
    end
  end

  defp salvage(conn, run) do
    node = conn.assigns[:current_node]

    with true <- is_binary(run) and Regex.match?(@run_re, run),
         true <- not is_nil(node),
         {:ok, pid, ctx} <- salvage_context(node, run) do
      {:ok, pid, ctx}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  # A live session answers from its own caps. A node with no session at all (its controller has
  # not reconnected since a primary restart, but its pods' snapshotters upload on their own,
  # bd-19pjjy) is answered from the persisted node; there is then no session to tell of the ingest.
  defp salvage_context(node, run) do
    case Registry.lookup(node.id) do
      pid when is_pid(pid) ->
        with {:ok, ctx} <- Salvage.context(pid, run), do: {:ok, pid, ctx}

      _ ->
        with {:ok, ctx} <- Salvage.context_for_node(node, run), do: {:ok, nil, ctx}
    end
  end

  defp authorize(conn, run) do
    node = conn.assigns[:current_node]

    with true <- is_binary(run) and Regex.match?(@run_re, run),
         true <- not is_nil(node),
         pid when is_pid(pid) <- Registry.lookup(node.id),
         {:ok, ctx} <- Session.checkout_context(pid, run) do
      {:ok, pid, ctx}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp scratch, do: Checkout.scratch_dir(Agent.data_home())

  defp reject(conn, {:veto, kind, detail}) do
    conn
    |> put_status(422)
    |> json(%{
      error: %{
        message: "Run cannot be placed on a node: #{kind}",
        veto: to_string(kind),
        detail: to_string(detail)
      }
    })
  end

  defp reject(conn, {:too_large, _}), do: error(conn, 413, "Bundle too large")

  defp reject(conn, {:prerequisites_missing, _}),
    do: error(conn, 409, "Bundle prerequisites are not on the primary")

  defp reject(conn, :no_branch), do: error(conn, 404, "Not found")

  defp reject(conn, reason)
       when is_tuple(reason) or is_atom(reason),
       do: error(conn, 422, "Checkout refused: #{summary(reason)}")

  defp summary({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp summary({tag, _, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp summary(tag) when is_atom(tag), do: Atom.to_string(tag)

  defp error(conn, status, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{message: message}})
  end
end
