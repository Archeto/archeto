defmodule ArchetoWeb.HealthController do
  @moduledoc """
  Kubernetes probes (bd-7hfxfx). Both are unauthenticated and carry no detail.

    * `GET /healthz` — liveness: 200 while the BEAM and endpoint serve. No DB.
    * `GET /readyz` — readiness: 200, or 503 `{"status":"unavailable","reason":...}`
      (`Archeto.Health.ready/1`). While repos are still being cloned or a clone
      failed, the 503 also lists the repos (`"reason":"repos","repos":[...]`).
  """
  use ArchetoWeb, :controller

  def healthz(conn, _params), do: json(conn, %{status: "ok"})

  def readyz(conn, _params) do
    opts = Application.get_env(:archeto, :health, [])

    case Archeto.Health.ready(opts) do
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
