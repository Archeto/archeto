defmodule ArchetoWeb.Api.ScreenshotsController do
  @moduledoc """
  `POST /api/issues/:task_id/screenshots/check` (bd-adrym0): the `arb done` screenshots-plan check
  (`Archeto.Screenshots.TaskCheck`), asked early. The CLI twin is `archeto screenshots check`, the
  MCP twin `screenshots_plan_check`. Own task for a worker (`ApiPolicy` `:own_task`).
  """

  use ArchetoWeb, :controller

  alias Archeto.Screenshots.TaskCheck

  action_fallback(ArchetoWeb.Api.FallbackController)

  def check(conn, %{"task_id" => task_id} = params) when is_binary(task_id) and task_id != "" do
    with {:ok, result} <- TaskCheck.run(task_id, plan: Map.get(params, "plan")) do
      json(conn, result)
    end
  end

  def check(_conn, _params),
    do: {:error, {:invalid_request, "task_id path parameter is required"}}
end
