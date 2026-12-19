defmodule ArchetoWeb.AttachmentController do
  @moduledoc """
  Serves a ticket attachment's bytes to the dashboard (`GET /attachments/:id`,
  bd-5hlegn, bd-0vq96f; `docs/design/ui-screenshot-capture.md` §10).

  Behind the dashboard gate like every page. The bytes came from a worker or an
  operator, so they are treated as hostile. There are two kinds of attachment and
  two ways out:

    * **image** (a screenshot): served inline only when provably a raster image.
      The stored type must be on the allowlist (`image/png`, `image/jpeg`,
      `image/webp`), and the bytes are re-sniffed by magic number and must agree
      with it. Anything else (HTML, SVG, a mismatched blob) is `415`, never
      inline, and the response body is a fixed plain-text message, not the bytes.
    * **file** (anything else: SVG, HTML, fonts, archives, documents, ...): always
      a **download**. `Content-Type: application/octet-stream` and
      `Content-Disposition: attachment; filename="<sanitised>"`, whatever the
      stored `content_type` says, so a browser never renders it on the
      dashboard's origin. The bytes are re-hashed against the recorded sha256
      first; a blob that no longer matches is `410`, not served.

  Every response, errors included, carries `X-Content-Type-Options: nosniff`,
  `Content-Security-Policy: default-src 'none'; img-src 'self'; sandbox` and an
  explicit `Content-Disposition` (`inline` only for a verified raster).

  The `Content-Type` is chosen from literals, never copied from the record. A blob
  that retention deleted is `410 Gone`; the API and MCP return metadata and this
  URL (or, for a worker, the bytes as base64 with their sha256), never a page.
  """

  use ArchetoWeb, :controller

  alias Archeto.Attachments
  alias Archeto.Attachments.Image

  plug :lock_down

  def show(conn, %{"id" => id}) do
    case Attachments.get(id) do
      nil -> send_plain(conn, 404, "no such attachment")
      %Attachments.Attachment{kind: "file"} = att -> download(conn, att)
      %Attachments.Attachment{} = att -> image(conn, att)
    end
  end

  defp image(conn, att) do
    with :ok <- check_type(att.content_type),
         {:ok, data} <- Attachments.read_blob(att),
         :ok <- check_bytes(data, att.content_type) do
      serve_image(conn, att.content_type, data)
    else
      {:error, :pruned} -> send_plain(conn, 410, "this attachment was pruned by retention")
      {:error, :missing} -> send_plain(conn, 410, "the attachment's file is gone")
      {:error, :unsupported} -> send_plain(conn, 415, "not a servable image type")
    end
  end

  defp download(conn, att) do
    case Attachments.fetch(att) do
      {:ok, data, _sha} ->
        send_file_download(conn, download_name(att), data)

      {:error, :pruned} ->
        send_plain(conn, 410, "this attachment was pruned by retention")

      {:error, :missing} ->
        send_plain(conn, 410, "the attachment's file is gone")

      {:error, :integrity} ->
        send_plain(conn, 410, "the attachment's file no longer matches its recorded hash")
    end
  end

  # Applied to every response. `attachment` is the safe default; a verified
  # raster overrides it with `inline` in `send_image/2`.
  defp lock_down(conn, _opts) do
    conn
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", "default-src 'none'; img-src 'self'; sandbox")
    |> put_resp_header("content-disposition", "attachment")
  end

  defp check_type(type) do
    if type in Image.types(), do: :ok, else: {:error, :unsupported}
  end

  # The bytes must sniff as the very type the record claims.
  defp check_bytes(data, type) do
    case Image.inspect_binary(data) do
      {:ok, %{type: ^type}} -> :ok
      _ -> {:error, :unsupported}
    end
  end

  # The content type is a literal per clause, never the record's string.
  defp serve_image(conn, "image/png", data),
    do: conn |> put_resp_content_type("image/png", nil) |> send_image(data)

  defp serve_image(conn, "image/jpeg", data),
    do: conn |> put_resp_content_type("image/jpeg", nil) |> send_image(data)

  defp serve_image(conn, "image/webp", data),
    do: conn |> put_resp_content_type("image/webp", nil) |> send_image(data)

  # The only place image bytes leave inline. `data` was verified against its type by
  # magic number in `check_bytes/2`, so what is sent is a raster image served
  # `nosniff` under a sandboxing CSP, not attacker markup. Sobelow cannot see that
  # validation, hence this narrow skip on XSS.SendResp only (XSS.ContentType is not
  # skipped).
  # sobelow_skip ["XSS.SendResp"]
  defp send_image(conn, data) do
    conn
    |> put_resp_header("content-disposition", "inline")
    |> put_resp_header("cache-control", "private, max-age=3600, immutable")
    |> send_resp(200, data)
  end

  # A non-image is never rendered: a generic content type, `attachment`, and the
  # lock-down headers from `lock_down/2`. Whatever the bytes are (HTML, SVG with
  # script), the browser saves them rather than interpreting them on this origin.
  # sobelow_skip ["XSS.SendResp"]
  defp send_file_download(conn, name, data) do
    conn
    |> put_resp_content_type("application/octet-stream", nil)
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{name}"))
    |> put_resp_header("cache-control", "private, max-age=3600, immutable")
    |> send_resp(200, data)
  end

  # The saved name: the last path segment, reduced to characters that cannot
  # break out of the quoted header value or name a directory.
  defp download_name(att) do
    base = Path.basename(att.path || att.filename || att.sha256)
    cleaned = String.replace(base, ~r/[^A-Za-z0-9._ -]/u, "_")

    if String.trim(cleaned, "._ ") == "",
      do: "attachment-#{String.slice(att.sha256, 0, 12)}",
      else: cleaned
  end

  defp send_plain(conn, status, message) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, message)
  end
end
