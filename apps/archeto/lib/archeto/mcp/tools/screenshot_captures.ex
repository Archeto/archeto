defmodule Archeto.MCP.Tools.ScreenshotCaptures do
  @moduledoc """
  `screenshot_captures_list` and `screenshot_captures_summary` (bd-utkc2j): the MCP twins of
  `GET /api/screenshots/{captures,summary}`, rendering `Archeto.Screenshots.CaptureStats`.
  Coordinator only, with the usual `workspace` rule (omitted → all workspaces).
  """

  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools
  alias Archeto.Screenshots.CaptureStats

  @spec screenshot_captures_list(Scope.t(), map()) ::
          {:ok, map()} | {:error, {atom(), String.t()}}
  def screenshot_captures_list(%Scope{} = scope, args),
    do: report(scope, args, &CaptureStats.list/1)

  @spec screenshot_captures_summary(Scope.t(), map()) ::
          {:ok, map()} | {:error, {atom(), String.t()}}
  def screenshot_captures_summary(%Scope{} = scope, args),
    do: report(scope, args, &CaptureStats.summary/1)

  defp report(scope, args, fun) do
    with {:ok, ws_id} <- Tools.authorized_workspace(scope, args),
         {:ok, opts} <- CaptureStats.parse(args) do
      {:ok, fun.(Keyword.put(opts, :workspace_id, ws_id))}
    end
  end
end
