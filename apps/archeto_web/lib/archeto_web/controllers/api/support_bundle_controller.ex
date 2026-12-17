defmodule ArchetoWeb.Api.SupportBundleController do
  @moduledoc """
  `GET /api/support/bundle` — the diagnostics bundle as
  `{"filename", "data_base64"}` for `arb support bundle`. `:operator` in
  `ArchetoWeb.ApiPolicy`.
  """
  use ArchetoWeb, :controller

  def show(conn, _params), do: respond(conn, [])

  # `POST /api/support/bundle`: same, plus client-side `extra_files` (the CLI's doctor checks).
  def create(conn, params), do: respond(conn, extra_files: Map.get(params, "extra_files", %{}))

  defp respond(conn, opts) do
    case Archeto.Support.Bundle.build(opts) do
      {:ok, %{filename: filename, data: data}} ->
        json(conn, %{filename: filename, data_base64: Base.encode64(data)})

      {:error, reason} ->
        conn |> put_status(500) |> json(%{error: "bundle_failed", detail: inspect(reason)})
    end
  end
end
