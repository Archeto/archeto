defmodule Archeto.Attachments.FileType do
  @moduledoc """
  The informational content type of a non-image ticket attachment (bd-0vq96f).

  Taken from the file's extension through a fixed table, and from nothing else:
  not a client-supplied type, not the bytes. It is a label for the ticket page and
  the API, never an instruction to a browser: the dashboard serves every
  non-image attachment as `application/octet-stream` with
  `Content-Disposition: attachment` (`ArchetoWeb.AttachmentController`).

  The raster extensions (`png`, `jpg`, `jpeg`, `webp`) are deliberately **not** in
  the table. A file only gets an `image/*` raster type by passing the magic-number
  sniff (`Archeto.Attachments.Image`); a `.png` of HTML is `application/octet-stream`.
  """

  @generic "application/octet-stream"

  @types %{
    # fonts
    "woff2" => "font/woff2",
    "woff" => "font/woff",
    "ttf" => "font/ttf",
    "otf" => "font/otf",
    "eot" => "application/vnd.ms-fontobject",
    # vector / icons / other images the store does not render
    "svg" => "image/svg+xml",
    "ico" => "image/vnd.microsoft.icon",
    "gif" => "image/gif",
    "avif" => "image/avif",
    "bmp" => "image/bmp",
    # text and data
    "json" => "application/json",
    "md" => "text/markdown",
    "markdown" => "text/markdown",
    "txt" => "text/plain",
    "log" => "text/plain",
    "csv" => "text/csv",
    "css" => "text/css",
    "html" => "text/html",
    "htm" => "text/html",
    "js" => "text/javascript",
    "mjs" => "text/javascript",
    "ts" => "text/plain",
    "xml" => "application/xml",
    "yaml" => "application/yaml",
    "yml" => "application/yaml",
    "toml" => "application/toml",
    # documents
    "pdf" => "application/pdf",
    "doc" => "application/msword",
    "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xls" => "application/vnd.ms-excel",
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "ppt" => "application/vnd.ms-powerpoint",
    "pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    # archives
    "zip" => "application/zip",
    "tar" => "application/x-tar",
    "gz" => "application/gzip",
    "tgz" => "application/gzip",
    "bz2" => "application/x-bzip2",
    "xz" => "application/x-xz",
    "7z" => "application/x-7z-compressed"
  }

  @doc "The generic type given to anything the table does not know."
  @spec generic() :: String.t()
  def generic, do: @generic

  @doc "The content type for `name` (a filename or relative path), by extension."
  @spec content_type(String.t() | nil) :: String.t()
  def content_type(nil), do: @generic

  def content_type(name) when is_binary(name) do
    ext = name |> Path.extname() |> String.trim_leading(".") |> String.downcase()
    Map.get(@types, ext, @generic)
  end
end
