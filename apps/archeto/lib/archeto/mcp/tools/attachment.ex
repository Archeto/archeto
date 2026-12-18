defmodule Archeto.MCP.Tools.Attachment do
  @moduledoc """
  `Archeto.MCP.Tools` handlers for ticket attachments (`Archeto.Attachments`,
  bd-5hlegn): `ticket_attach` and `ticket_attachment_list`, the MCP twins of
  `POST|GET /api/issues/:id/attachments`.

  Scoping is the same as every ticket tool: a worker reaches its **own** task
  only (`Tools.resolve_task_id/3`), a coordinator any ticket in the workspaces it
  may reach (`Tools.fetch_task/3` reports another workspace's id as not-found, so
  existence does not leak). The attachment's `source` comes from the caller's
  tier (`worker`, `coordinator`, or `operator` over the operator socket) and is
  **never an argument**: a client cannot claim to be the capture pass.
  """

  alias Archeto.Attachments
  alias Archeto.Attachments.Request
  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools

  @doc "Attach a file (base64 `data`), or a batch (`files`), to a ticket."
  @spec ticket_attach(Scope.t(), map()) :: {:ok, map()} | {:error, {atom(), String.t()}}
  def ticket_attach(%Scope{} = scope, args) do
    with :ok <- reject_source(args),
         {:ok, task_id} <- Tools.resolve_task_id(scope, args, "id"),
         {:ok, issue} <- Tools.fetch_task(scope, args, task_id) do
      Request.attach(issue, args, source(scope))
    end
  end

  @doc """
  One attachment's bytes, base64, with the sha256 recorded when it was attached
  (re-checked against the stored bytes before they are returned). A worker reads
  its own ticket's attachments; a coordinator names the ticket.
  """
  @spec ticket_attachment_get(Scope.t(), map()) :: {:ok, map()} | {:error, {atom(), String.t()}}
  def ticket_attachment_get(%Scope{} = scope, args) do
    with {:ok, task_id} <- Tools.resolve_task_id(scope, args, "id"),
         {:ok, issue} <- Tools.fetch_task(scope, args, task_id),
         {:ok, att_id} <- attachment_id(args),
         {:ok, att} <- own_attachment(issue, att_id),
         {:ok, data, sha} <- fetch_bytes(att) do
      {:ok,
       %{
         attachment: Attachments.serialize(att),
         encoding: "base64",
         sha256: sha,
         data: Base.encode64(data)
       }}
    end
  end

  defp attachment_id(args) do
    case args["attachment_id"] do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, {:invalid, "`attachment_id` is required (see ticket_attachment_list)"}}
    end
  end

  # Existence does not leak across tickets: another ticket's attachment is not-found.
  defp own_attachment(issue, att_id) do
    case Attachments.get(att_id) do
      %{task_id: task_id} = att when task_id == issue.id -> {:ok, att}
      _ -> {:error, {:not_found, "attachment #{att_id} not found on ticket #{issue.id}"}}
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
        {:error,
         {:conflict,
          "the stored bytes no longer match the recorded sha256; refusing to return them"}}
    end
  end

  @doc "A ticket's attachments, oldest first: metadata and a dashboard URL, never bytes."
  @spec ticket_attachment_list(Scope.t(), map()) ::
          {:ok, map()} | {:error, {atom(), String.t()}}
  def ticket_attachment_list(%Scope{} = scope, args) do
    with {:ok, task_id} <- Tools.resolve_task_id(scope, args, "id"),
         {:ok, issue} <- Tools.fetch_task(scope, args, task_id) do
      {:ok,
       %{
         task_id: issue.id,
         attachments: Enum.map(Attachments.list(issue.id), &Attachments.serialize/1)
       }}
    end
  end

  @doc false
  @spec source(Scope.t()) :: String.t()
  def source(%Scope{tier: :worker}), do: "worker"
  def source(%Scope{tier: :coordinator, operator: true}), do: "operator"
  def source(%Scope{}), do: "coordinator"

  defp reject_source(args) do
    if Map.has_key?(args, "source"),
      do: {:error, {:invalid, "`source` is set by the server, not by the caller"}},
      else: :ok
  end
end
