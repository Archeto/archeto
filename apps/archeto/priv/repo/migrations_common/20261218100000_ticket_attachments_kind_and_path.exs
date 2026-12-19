defmodule Archeto.Repo.Migrations.TicketAttachmentsKindAndPath do
  @moduledoc """
  Ticket attachments take any file type (bd-0vq96f): `kind` says whether a row
  is a verified raster `"image"` (the screenshot path, unchanged) or a plain
  `"file"` (a font, SVG, archive, document, ...), and `path` is the optional
  relative path the file keeps when a folder is attached
  (`repo/apps/.../favicon.ico`). Every existing row is an image.
  """

  use Ecto.Migration

  def change do
    alter table(:ticket_attachments) do
      add :kind, :text, null: false, default: "image"
      add :path, :text
    end
  end
end
