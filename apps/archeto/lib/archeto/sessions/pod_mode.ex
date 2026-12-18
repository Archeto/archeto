defmodule Archeto.Sessions.PodMode do
  @moduledoc """
  Coordinator sessions are **not supported** when the server runs as a pod
  (K8S-16, bd-d5ziw3; design bd-1ox9yn §2 row 18).

  "Pod mode" is the Postgres flavour (`Archeto.Repo.adapter_flavour/0`), the
  build the server pod runs. A browser/PTY coordinator session is a tmux
  session on the server host: its raw transcript, tmux socket and PTY live on
  that host's disk, and the session runner (`Archeto.Sessions.Runner`) shells
  out to a local `tmux`. A pod has an ephemeral, per-replica filesystem and no
  tmux, so there is nothing durable to ship and nothing to attach to.

  Decision: they stay unsupported rather than gaining an `ObjectStore`-backed
  transcript path. Run/worker transcripts, prompts and the session-JSONL archive
  already go to the object store (K8S-10); coordinator work in a cluster runs as
  a worker on a node, or as a coordinator session on a host-mode (SQLite)
  install. `arb server doctor` surfaces this through the `tmux` check, which
  warns when `GET /api/server/tmux` reports `pod_mode: true`.
  """

  @message "coordinator sessions are not supported in pod mode (Postgres flavour): their " <>
             "transcripts and tmux sockets live on the server host, which a pod does not " <>
             "keep. Run coordinator sessions on a host-mode install."

  @doc "Whether coordinator sessions are unsupported for `flavour`."
  @spec unsupported?(Archeto.DbFlavour.flavour()) :: boolean()
  def unsupported?(flavour \\ Archeto.DbFlavour.current()), do: flavour == :postgres

  @doc "The operator-facing explanation, or `nil` when sessions are supported."
  @spec message(Archeto.DbFlavour.flavour()) :: String.t() | nil
  def message(flavour \\ Archeto.DbFlavour.current()) do
    if unsupported?(flavour), do: @message
  end
end
