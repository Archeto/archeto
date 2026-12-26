defmodule ArchetoWeb.Api.ScreenshotCapturesController do
  @moduledoc """
  `GET /api/screenshots/captures` and `GET /api/screenshots/summary` (bd-utkc2j): the screenshot
  capture records and their per-repo summary over `days`. The CLI twin is `archeto screenshots
  list|stats`, the MCP twins `screenshot_captures_list` and `screenshot_captures_summary`; all
  render `Archeto.Screenshots.CaptureStats`. Coordinator or `research_read` (`ApiPolicy`); a
  workspace-bound token reads its own workspace only.
  """

  use ArchetoWeb, :controller

  alias Archeto.Params
  alias Archeto.Screenshots.CaptureStats
  alias ArchetoWeb.Api.WorkspaceParam

  action_fallback(ArchetoWeb.Api.FallbackController)

  def index(conn, params), do: report(conn, params, &CaptureStats.list/1)

  def summary(conn, params), do: report(conn, params, &CaptureStats.summary/1)

  defp report(conn, params, fun) do
    with {:ok, ws_id} <- WorkspaceParam.resolve(conn, params, :read),
         {:ok, opts} <- params |> CaptureStats.parse() |> Params.to_rest() do
      json(conn, fun.(Keyword.put(opts, :workspace_id, ws_id)))
    end
  end
end
