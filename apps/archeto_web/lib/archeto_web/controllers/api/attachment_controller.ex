defmodule ArchetoWeb.Api.AttachmentController do
  @moduledoc """
  Ticket attachments over REST (`Archeto.Attachments`, bd-5hlegn, bd-0vq96f) — the
  twin of the `ticket_attach` / `ticket_attachment_list` / `ticket_attachment_get`
  MCP tools.

    * `GET  /api/issues/:task_id/attachments` — the ticket's attachments, oldest
      first: metadata (`kind`, relative `path`, `sha256`, ...) and a dashboard
      `url`, never bytes
    * `GET  /api/issues/:task_id/attachments/:id` — one attachment's bytes:
      `data` (base64) and its `sha256`, re-checked against the stored bytes
    * `POST /api/issues/:task_id/attachments` — JSON body: either `data` (one
      file, base64) plus optional `filename`, `caption`, `path`, and for images
      `role`, `shot_id`, `viewport`, `theme`; or `files` (a list of such objects,
      one per file, attached all or nothing). Any file type is accepted: an image
      (png, webp, jpg) keeps the screenshot path, everything else is stored as a
      plain file the dashboard only serves as a download. 201 with `attachment`
      (or `attachments` for a batch); 422 for a bad file, path or oversize file;
      409 when a ticket or store ceiling is reached.

  Access is `ArchetoWeb.ApiPolicy` `:own_task`: a coordinator, or a worker on its
  own ticket. A token bound to one workspace reaches only that workspace's
  tickets (another's is a 404). The `source` is derived from the token's tier and
  is not a parameter: a body naming one is refused.
  """

  use ArchetoWeb, :controller

  alias Archeto.Attachments
  alias Archeto.Attachments.Request
  alias Archeto.MCP.Tools.Attachment, as: AttachmentTool
  alias Archeto.Tasks.Issue
  alias ArchetoWeb.Api.WorkspaceParam

  action_fallback(ArchetoWeb.Api.FallbackController)

  def index(conn, %{"task_id" => task_id} = params) do
    with {:ok, issue} <- fetch_issue(conn, task_id, params) do
      json(conn, %{
        task_id: issue.id,
        attachments: Enum.map(Attachments.list(issue.id), &Attachments.serialize/1)
      })
    end
  end

  def show(conn, %{"task_id" => task_id, "id" => id} = params) do
    with {:ok, issue} <- fetch_issue(conn, task_id, params),
         %Attachments.Attachment{task_id: ^task_id} = att <- Attachments.get(id) || :none,
         {:ok, data, sha} <- fetch_bytes(att) do
      json(conn, %{
        attachment: Attachments.serialize(att),
        task_id: issue.id,
        encoding: "base64",
        sha256: sha,
        data: Base.encode64(data)
      })
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def create(conn, %{"task_id" => task_id} = params) do
    with :ok <- reject_source(params),
         {:ok, issue} <- fetch_issue(conn, task_id, params),
         {:ok, body} <- Request.attach(issue, params, source(conn)) do
      conn |> put_status(:created) |> json(body)
    end
  end

  defp fetch_bytes(att) do
    case Attachments.fetch(att) do
      {:ok, data, sha} ->
        {:ok, data, sha}

      {:error, :pruned} ->
        {:error, {:conflict, "this attachment's bytes were pruned by retention"}}

      {:error, :missing} ->
        {:error, {:conflict, "the attachment's file is gone from the store"}}

      {:error, :integrity} ->
        {:error, {:conflict, "the stored bytes no longer match the recorded sha256"}}
    end
  end

  defp fetch_issue(conn, task_id, params) do
    with {:ok, ws_id} <- WorkspaceParam.resolve(conn, params, :read),
         {:ok, %Issue{} = issue} <- Ash.get(Issue, task_id),
         true <- is_nil(ws_id) or issue.workspace_id == ws_id do
      {:ok, issue}
    else
      _ -> {:error, :not_found}
    end
  end

  defp reject_source(params) do
    if Map.has_key?(params, "source"),
      do: {:error, {:invalid, "`source` is set by the server, not by the caller"}},
      else: :ok
  end

  defp source(conn) do
    case conn.assigns[:mcp_scope] do
      %Archeto.MCP.Scope{} = scope -> AttachmentTool.source(scope)
      _ -> "coordinator"
    end
  end
end
