defmodule Archeto.Doctor.PodMode do
  @moduledoc """
  `arb doctor`: the pod-mode checks (K8S-14, bd-7n30mb), served at
  `GET /api/server/pod_mode`. Empty outside pod mode (`Archeto.PodMode`), so a host
  install's doctor is unchanged.

  Rows (`id`):

    * `screenshots` — can this pod run the screenshot capture sandbox (bubblewrap in
      user namespaces)? A pod with the default seccomp profile or without user
      namespaces cannot; capture is then **refused** (skipped with "capture needs a
      sandbox: ..."), never run unsandboxed (`Archeto.Screenshots.Capture.Sandbox`).
    * `pty_sessions` — coordinator PTY sessions need a local terminal host and are
      unsupported in a pod: always a warning.
    * `install_id` — the install id the node containers are labelled with comes from
      config (`WARDMAST_INSTALL_ID` / `_FILE`), not the data volume.

  A row is `%{id, status: "ok" | "warn" | "fail", detail, hint}`.
  """

  alias Archeto.PodMode
  alias Archeto.Screenshots.Capture.Sandbox.Bwrap

  @type row :: %{
          required(:id) => String.t(),
          required(:status) => String.t(),
          required(:detail) => String.t(),
          required(:hint) => String.t() | nil
        }

  @doc """
  The report. Option `:capture_status` is a 0-arity function returning `:ok | {:error,
  reason}` (default: the real, cached `Bwrap.status/0` probe); a test seam.
  """
  @spec report(keyword()) :: %{enabled: boolean(), checks: [row()]}
  def report(opts \\ []) do
    if PodMode.enabled?() do
      %{
        enabled: true,
        checks: [screenshots(opts), pty_sessions(), install_id()]
      }
    else
      %{enabled: false, checks: []}
    end
  end

  defp screenshots(opts) do
    case capture_status(opts) do
      :ok ->
        row("screenshots", "ok", "screenshot capture works: bubblewrap runs in a user namespace")

      {:error, reason} ->
        row(
          "screenshots",
          "warn",
          "screenshot capture is refused in this pod: #{reason}",
          "Screenshot capture runs the app in bubblewrap, which needs unprivileged user " <>
            "namespaces: run the pod with a seccomp profile that allows them (not the default " <>
            "RuntimeDefault on a hardened node) and install bubblewrap in the image. " <>
            "Without it, capture is skipped, never run unsandboxed."
        )
    end
  end

  defp capture_status(opts) do
    fun = Keyword.get(opts, :capture_status, &Bwrap.status/0)

    case fun.() do
      :ok -> :ok
      {:error, reason} -> {:error, describe(reason)}
      other -> {:error, inspect(other)}
    end
  rescue
    e -> {:error, "the capture probe raised: " <> Exception.message(e)}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: Bwrap.describe(reason)

  defp pty_sessions do
    row(
      "pty_sessions",
      "warn",
      "coordinator PTY sessions are unsupported in pod mode (they need a local terminal host)",
      "Run coordinator sessions on a workstation against this server; workers run on nodes."
    )
  end

  defp install_id do
    case PodMode.install_id() do
      {:ok, _} ->
        row("install_id", "ok", "the install id comes from config (WARDMAST_INSTALL_ID)")

      :none ->
        row(
          "install_id",
          "warn",
          "the install id is read from the data volume: a replacement pod on a fresh volume " <>
            "mints a new one and orphans the node containers labelled with the old id",
          "Set WARDMAST_INSTALL_ID (or WARDMAST_INSTALL_ID_FILE to a mounted Secret) in the chart."
        )

      {:error, message} ->
        row("install_id", "fail", message, "Fix WARDMAST_INSTALL_ID or WARDMAST_INSTALL_ID_FILE.")
    end
  end

  defp row(id, status, detail, hint \\ nil),
    do: %{id: id, status: status, detail: detail, hint: hint}
end
