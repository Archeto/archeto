defmodule ArchetoWeb.HealthControllerTest do
  use ArchetoWeb.ConnCase, async: false

  alias Archeto.Shutdown

  setup do
    Shutdown.reset()
    previous = Application.fetch_env(:archeto, :health)

    on_exit(fn ->
      Shutdown.reset()

      case previous do
        {:ok, v} -> Application.put_env(:archeto, :health, v)
        :error -> Application.delete_env(:archeto, :health)
      end
    end)

    :ok
  end

  test "GET /healthz is 200 without auth and never touches the repo", %{conn: conn} do
    Application.put_env(:archeto, :health, repo_check: fn -> raise "db touched" end)
    conn = get(conn, "/healthz")
    assert response(conn, 200)
    assert json_response(conn, 200) == %{"status" => "ok"}
  end

  test "GET /readyz is 200 when ready", %{conn: conn} do
    Application.put_env(:archeto, :health, required: [Archeto.PubSub])
    conn = get(conn, "/readyz")
    assert json_response(conn, 200) == %{"status" => "ok"}
  end

  test "GET /readyz is 503 with a short reason when the repo fails", %{conn: conn} do
    Application.put_env(:archeto, :health,
      required: [],
      repo_check: fn -> {:error, %{secret: "postgres://user:pw@host/db"}} end
    )

    conn = get(conn, "/readyz")
    body = json_response(conn, 503)
    assert body == %{"status" => "unavailable", "reason" => "database"}
    refute response(conn, 503) =~ "postgres"
  end

  test "GET /readyz is 503 naming the repos whose clone failed", %{conn: conn} do
    Application.put_env(:archeto, :health,
      required: [],
      repos_check: fn -> {:error, {:repos, ["acme"]}} end
    )

    conn = get(conn, "/readyz")

    assert json_response(conn, 503) == %{
             "status" => "unavailable",
             "reason" => "repos",
             "repos" => ["acme"]
           }
  end

  test "GET /readyz flips to 503 while draining", %{conn: conn} do
    Application.put_env(:archeto, :health, required: [])
    Shutdown.mark_draining()
    conn = get(conn, "/readyz")
    assert json_response(conn, 503) == %{"status" => "unavailable", "reason" => "draining"}
  end
end
