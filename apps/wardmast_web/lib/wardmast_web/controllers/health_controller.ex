defmodule WardmastWeb.HealthController do
  @moduledoc """
  Kubernetes probes (bd-7hfxfx). Both are unauthenticated and carry no detail.

    * `GET /healthz` — liveness: 200 while the BEAM and endpoint serve. No DB.
    * `GET /readyz` — readiness: 200, or 503 `{"status":"unavailable","reason":...}`
      (`Wardmast.Health.ready/1`). While repos are still being cloned or a clone
      failed, the 503 also lists the repos (`"reason":"repos","repos":[...]`).
  """
  use WardmastWeb, :controller

  def healthz(conn, _params), do: json(conn, %{status: "ok"})

  def readyz(conn, _params) do
    opts = Application.get_env(:wardmast, :health, [])

    case Wardmast.Health.ready(opts) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, {:repos, names}} ->
        conn
        |> put_status(503)
        |> json(%{status: "unavailable", reason: "repos", repos: names})

      {:error, reason} ->
        conn
        |> put_status(503)
        |> json(%{status: "unavailable", reason: Atom.to_string(reason)})
    end
  end
end
