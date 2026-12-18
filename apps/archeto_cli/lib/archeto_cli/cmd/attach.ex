defmodule ArchetoCli.Cmd.Attach do
  @moduledoc """
  Ticket attachments from the command line (bd-0vq96f). A ticket takes any file:
  fonts, SVG, favicons, PNGs, CSS, JSON, Markdown, documents, archives. Images
  (png, webp, jpg) keep the screenshot path; everything else is stored as a plain
  file the dashboard only serves as a download, never inline.

      archeto ticket attach <id> <path>... [--path-prefix <dir>] [--caption <text>] [--json]
      archeto ticket attachments <id> [--json]
      archeto ticket attachment-get <id> <attachment-id> [--out <file>]

  `attach` takes files and folders. A folder is walked recursively and each file
  keeps its path relative to the folder's parent, so `archeto ticket attach bd-1 kit/`
  stores `kit/fonts/Inter.woff2` and `kit/favicon.ico`; `--path-prefix design` puts
  everything under `design/`. Symlinks are skipped, never followed. Files go up in
  batches of at most 4 MiB (the server reads a request body up to about 8 MB); one
  batch is all-or-nothing, a folder bigger than 4 MiB is several batches.
  Limits (server config): 5 MiB per non-image file, 2 MiB per image, 100 MiB and
  200 files per ticket.

  `attachments` lists a ticket's attachments (id, kind, path, size, sha256).

  `attachment-get` downloads one attachment's bytes (base64 over the API) and
  checks them against the sha256 recorded when the file was attached before it
  writes anything. `--out` names the file (default: the attachment's path under
  the current directory, creating folders; it refuses a path that leaves it).

  A worker reaches the same bytes through the `ticket_attachment_get` MCP tool, or
  from `.arbiter/attachments/` when the workspace materialises attachments at
  dispatch (`config :archeto, :attachments, materialize: true`).
  """

  alias ArchetoCli.{ArgParser, Client, Output}

  # Raw bytes per POST: base64 inflates by 4/3, and the server parses up to ~8 MB.
  @batch_bytes 4 * 1024 * 1024
  @attach_switches [path_prefix: :string, caption: :string, json: :boolean]
  @json_switch [json: :boolean]
  @get_switches [out: :string]

  def run(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {opts, rest, _mode} =
        ArgParser.parse(argv, command: "archeto ticket attach", switches: @attach_switches)

      case rest do
        [] -> Output.die("attach requires a ticket id and at least one file or folder")
        [_id] -> Output.die("attach requires at least one file or folder after the ticket id")
        [id | paths] -> attach(id, paths, opts)
      end
    end
  end

  def run_list(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {opts, rest, _mode} =
        ArgParser.parse(argv, command: "archeto ticket attachments", switches: @json_switch)

      id = single_id(rest, "attachments")

      case Client.get("/api/issues/" <> id <> "/attachments") do
        {:ok, %{"attachments" => atts} = body} -> print_list(body, atts, opts)
        {:ok, other} -> Output.die("unexpected response: #{inspect(other)}")
        {:error, err} -> Output.die(err)
      end
    end
  end

  def run_get(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {opts, rest, _mode} =
        ArgParser.parse(argv, command: "archeto ticket attachment-get", switches: @get_switches)

      {id, att_id} =
        case rest do
          [id, att_id] -> {id, att_id}
          _ -> Output.die("attachment-get takes a ticket id and an attachment id")
        end

      case Client.get("/api/issues/" <> id <> "/attachments/" <> att_id) do
        {:ok, body} -> write_download(body, opts)
        {:error, err} -> Output.die(err)
      end
    end
  end

  # --- attach -----------------------------------------------------------------

  defp attach(id, paths, opts) do
    files =
      paths
      |> Enum.flat_map(&collect(&1, opts[:path_prefix]))
      |> Enum.uniq_by(& &1.path)

    if files == [], do: Output.die("nothing to attach: no regular files found")

    created =
      files
      |> batches()
      |> Enum.flat_map(&post_batch(id, &1, opts[:caption]))

    if opts[:json] do
      Output.emit_json(%{"attachments" => created})
    else
      IO.puts("attached #{length(created)} file(s) to #{id}:")

      Enum.each(
        created,
        &IO.puts("  #{&1["path"] || &1["filename"]}  (#{&1["byte_size"]} bytes)")
      )
    end
  end

  defp post_batch(id, files, caption) do
    entries =
      Enum.map(files, fn f ->
        %{"data" => Base.encode64(File.read!(f.abs)), "path" => f.path}
        |> put_caption(caption)
      end)

    case Client.post("/api/issues/" <> id <> "/attachments", %{"files" => entries}) do
      {:ok, %{"attachments" => atts}} -> atts
      {:ok, other} -> Output.die("unexpected response: #{inspect(other)}")
      {:error, err} -> Output.die(err)
    end
  end

  defp put_caption(entry, nil), do: entry
  defp put_caption(entry, caption), do: Map.put(entry, "caption", caption)

  # Greedy batches under @batch_bytes; a single file bigger than that goes alone.
  defp batches(files) do
    {done, current, _size} =
      Enum.reduce(files, {[], [], 0}, fn f, {done, current, size} ->
        if current != [] and size + f.size > @batch_bytes,
          do: {[Enum.reverse(current) | done], [f], f.size},
          else: {done, [f | current], size + f.size}
      end)

    Enum.reverse(if current == [], do: done, else: [Enum.reverse(current) | done])
  end

  defp collect(path, prefix) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        [file(path, Path.basename(path), size, prefix)]

      {:ok, %File.Stat{type: :directory}} ->
        root = Path.basename(Path.expand(path))
        walk(path, root, prefix)

      {:ok, %File.Stat{type: :symlink}} ->
        IO.puts(:stderr, "skipped symlink: #{path}")
        []

      {:ok, _} ->
        IO.puts(:stderr, "skipped (not a regular file): #{path}")
        []

      {:error, _} ->
        Output.die("no such file or directory: #{path}")
    end
  end

  defp walk(dir, rel, prefix) do
    dir
    |> File.ls!()
    |> Enum.sort()
    |> Enum.reject(&(&1 == ".git"))
    |> Enum.flat_map(fn name ->
      abs = Path.join(dir, name)
      rel_path = Path.join(rel, name)

      case File.lstat(abs) do
        {:ok, %File.Stat{type: :regular, size: size}} ->
          [file(abs, rel_path, size, prefix)]

        {:ok, %File.Stat{type: :directory}} ->
          walk(abs, rel_path, prefix)

        {:ok, %File.Stat{type: :symlink}} ->
          IO.puts(:stderr, "skipped symlink: #{abs}")
          []

        _ ->
          []
      end
    end)
  end

  defp file(abs, rel, size, nil), do: %{abs: abs, path: rel, size: size}
  defp file(abs, rel, size, prefix), do: %{abs: abs, path: Path.join(prefix, rel), size: size}

  # --- list / get -------------------------------------------------------------

  defp print_list(body, atts, opts) do
    cond do
      opts[:json] -> Output.emit_json(body)
      atts == [] -> IO.puts("(no attachments)")
      true -> print_rows(atts)
    end
  end

  defp print_rows(atts) do
    Enum.each(atts, fn a ->
      IO.puts(
        Enum.join(
          [
            a["id"],
            a["kind"] || "image",
            a["path"] || a["filename"] || "-",
            format_bytes(a["byte_size"]),
            String.slice(a["sha256"] || "", 0, 12)
          ],
          "  "
        )
      )
    end)
  end

  defp write_download(%{"data" => data, "sha256" => sha} = body, opts) do
    bytes =
      case Base.decode64(data) do
        {:ok, bytes} -> bytes
        :error -> Output.die("the server sent bytes that are not valid base64")
      end

    actual = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    if actual != sha,
      do: Output.die("sha256 mismatch: the server said #{sha}, the bytes hash to #{actual}")

    att = body["attachment"] || %{}
    dest = destination(opts[:out], att)
    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, bytes)
    IO.puts("wrote #{dest} (#{byte_size(bytes)} bytes, sha256 #{sha})")
  end

  defp write_download(other, _opts), do: Output.die("unexpected response: #{inspect(other)}")

  defp destination(nil, att) do
    name = att["path"] || att["filename"] || att["id"] || "attachment.bin"

    case Path.safe_relative(name) do
      {:ok, rel} when rel != "" ->
        rel

      _ ->
        Output.die(
          "the attachment's path #{inspect(name)} leaves the current directory; use --out"
        )
    end
  end

  defp destination(out, _att), do: out

  defp single_id([id], _verb), do: id
  defp single_id(_, verb), do: Output.die("#{verb} takes exactly one argument: the ticket id")

  defp format_bytes(n) when is_integer(n) and n >= 1_048_576,
    do: "#{Float.round(n / 1_048_576, 1)} MiB"

  defp format_bytes(n) when is_integer(n) and n >= 1024, do: "#{Float.round(n / 1024, 1)} KiB"
  defp format_bytes(n) when is_integer(n), do: "#{n} B"
  defp format_bytes(_), do: "-"
end
