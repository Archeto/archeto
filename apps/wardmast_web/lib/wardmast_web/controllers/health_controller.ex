defmodule WardmastWeb.HealthController do
  @moduledoc """
  Kubernetes probes (bd-7hfxfx). Both are unauthenticated and carry no detail.

    * `GET /healthz` — liveness: 200 while the BEAM and endpoint serve. No DB.
    * `GET /readyz` — readiness: 200, or 503 `{"status":"unavailable","reason":...}`
      (`Wardmast.Health.ready/1`).
  """
  use WardmastWeb, :controller

  def healthz(conn, _params), do: json(conn, %{status: "ok"})

  def readyz(conn, _params) do
    opts = Application.get_env(:wardmast, :health, [])

    case Wardmast.Health.ready(opts) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, reason} ->
        conn
        |> put_status(503)
        |> json(%{status: "unavailable", reason: Atom.to_string(reason)})
    end
  end
end
