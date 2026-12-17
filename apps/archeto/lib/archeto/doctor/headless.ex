defmodule Archeto.Doctor.Headless do
  @moduledoc """
  Whether the server is expected to run *without* agent CLIs (bd-c51abk, K8S-4b).

  Two situations make a missing CLI on the server intentional, not an error:

    * every workspace is `worker.placement: remote_only` — workers only ever run
      on nodes, so the server never spawns an agent itself;
    * agy holds a `:service_account` credential — agy authenticates with a Google
      Cloud service account, so the server has no `agy` login to probe.

  Server-side probes (`agy /usage`, `agy models`, the spawn canary, the doctor's
  CLI presence rows, the Codex MCP check) consult this and skip or report n/a
  instead of raising an error row or a boot warning. Every function rescues a
  database failure to `false`: with no answer, the probe runs as it always did.
  """

  import Ecto.Query, only: [from: 2]

  alias Archeto.Nodes.Placement
  alias Archeto.Tasks.Workspace

  @doc "True when `workspaces` is non-empty and every one places `remote_only`."
  @spec remote_only?([map()]) :: boolean()
  def remote_only?([_ | _] = workspaces),
    do: Enum.all?(workspaces, &(Placement.mode(&1) == :remote_only))

  def remote_only?(_), do: false

  @doc "True when the install has an active, non-deleted antigravity `:service_account` credential."
  @spec agy_service_account?() :: boolean()
  def agy_service_account? do
    query =
      from(c in "provider_credentials",
        join: a in "provider_accounts",
        on: a.id == c.provider_account_id,
        where:
          c.kind == "service_account" and c.active == true and a.enabled == true and
            a.provider == "antigravity" and is_nil(a.deleted_at),
        select: 1,
        limit: 1
      )

    Archeto.Repo.exists?(query)
  rescue
    _ -> false
  end

  @doc "True when every workspace in the install is `remote_only` (reads the database)."
  @spec server_remote_only?() :: boolean()
  def server_remote_only? do
    remote_only?(Ash.read!(Workspace))
  rescue
    _ -> false
  end

  @doc """
  True when the server's own `agy` CLI is intentionally unused: remote_only
  placement or a service-account credential. `:headless` (tests) overrides.
  """
  @spec agy_cli_skipped?(keyword()) :: boolean()
  def agy_cli_skipped?(opts \\ []) do
    case Keyword.fetch(opts, :headless) do
      {:ok, value} -> value == true
      :error -> server_remote_only?() or agy_service_account?()
    end
  end
end
