defmodule ArchetoWeb.Api.WorkspaceProfileParityTest do
  @moduledoc """
  CLI <-> MCP parity for `worker.repos.<repo>.profile` (bd-8pqw6x). `arb config
  set` / `get` go through `PATCH /api/workspaces/:id/config` and
  `GET /api/workspaces`; MCP through `workspace_config_set` / `_get`. Each
  surface reads what the other wrote, and both refuse the same bad value.
  """
  use ArchetoWeb.ConnCase, async: false

  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools
  alias Archeto.Tasks.Workspace

  @custom %{"extends" => "generic", "lockfiles" => ["go.sum"]}

  setup %{conn: conn} do
    ws = Ash.create!(Workspace, %{name: "parity", prefix: "pa"})

    {:ok,
     conn: put_req_header(conn, "accept", "application/json"),
     ws: ws,
     scope: %Scope{tier: :coordinator, workspace_id: ws.id}}
  end

  defp rest_profile(conn, ws) do
    %{"data" => workspaces} = json_response(get(conn, ~p"/api/workspaces"), 200)
    %{"config" => config} = Enum.find(workspaces, &(&1["id"] == ws.id))
    get_in(config, ["worker", "repos", "app", "profile"])
  end

  defp mcp_profile(scope) do
    {:ok, %{value: value}} =
      Tools.workspace_config_get(scope, %{"key" => "worker.repos.app.profile"})

    value
  end

  test "a profile the CLI writes reads the same over MCP", %{conn: conn, ws: ws, scope: scope} do
    patch = %{"worker" => %{"repos" => %{"app" => %{"profile" => @custom}}}}

    assert json_response(
             patch(conn, ~p"/api/workspaces/#{ws.id}/config", %{"patch" => patch}),
             200
           )

    assert mcp_profile(scope) == @custom
    assert rest_profile(conn, ws) == @custom
  end

  test "a profile MCP writes reads the same over the CLI's route", %{
    conn: conn,
    ws: ws,
    scope: scope
  } do
    assert {:ok, _} =
             Tools.workspace_config_set(scope, %{
               "key" => "worker.repos.app.profile",
               "value" => "elixir"
             })

    assert rest_profile(conn, ws) == "elixir"
    assert mcp_profile(scope) == "elixir"
  end

  test "both surfaces refuse an unknown profile", %{conn: conn, ws: ws, scope: scope} do
    patch = %{"worker" => %{"repos" => %{"app" => %{"profile" => "cobol"}}}}

    assert conn
           |> patch(~p"/api/workspaces/#{ws.id}/config", %{"patch" => patch})
           |> json_response(422)
           |> inspect() =~ "worker.repos.app.profile must be one of"

    assert {:error, {_, message}} =
             Tools.workspace_config_set(scope, %{
               "key" => "worker.repos.app.profile",
               "value" => "cobol"
             })

    assert message =~ "worker.repos.app.profile must be one of"
    assert rest_profile(conn, ws) == nil
  end
end
