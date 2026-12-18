defmodule Archeto.Health do
  @moduledoc """
  Readiness for `GET /readyz` (bd-7hfxfx). `GET /healthz` needs nothing from
  here: it is liveness and never touches the DB.

  Ready means: not draining (`Archeto.Shutdown`), this instance holds the leader
  lease where there is one (Postgres flavour, `Archeto.Leader`, K8S-13: a standby
  stays 503 until it has taken the lease and started the leader-only children),
  the Repo answers `SELECT 1`,
  and the core processes are up — the event bus (`Archeto.PubSub`), the
  scheduler (`Archeto.Board.Autopilot`), the merge queue
  (`Archeto.Workflows.MergeQueueSupervisor`), the dispatch queue
  (`Archeto.Workflows.DispatchQueueSupervisor`) and `Archeto.Worker.Supervisor`.

  It is also not ready while `Archeto.Repos.Provisioner` is still cloning or
  fetching the registered repos, or a clone failed (K8S-11, bd-2oszus); that
  reason names the repos (their `repo_paths` keys), nothing else about them.

  Returns only a coarse reason (`:draining | :not_leader | :database |
  :supervisors | {:repos, names}`), never an exception or process name, so the response leaks
  nothing.
  """

  alias Archeto.Shutdown

  @required [
    Archeto.PubSub,
    Archeto.Board.Autopilot,
    Archeto.Workflows.MergeQueueSupervisor,
    Archeto.Workflows.DispatchQueueSupervisor,
    Archeto.Worker.Supervisor
  ]

  @spec ready(keyword()) ::
          :ok
          | {:error, :draining | :not_leader | :database | :supervisors | {:repos, [String.t()]}}
  def ready(opts \\ []) do
    required = Keyword.get(opts, :required, @required)
    repo_check = Keyword.get(opts, :repo_check, &repo_check/0)
    repos_check = Keyword.get(opts, :repos_check, &Archeto.Repos.Provisioner.readiness/0)
    leader_check = Keyword.get(opts, :leader_check, &Archeto.Leader.readiness/0)

    cond do
      Shutdown.draining?() -> {:error, :draining}
      leader_check.() != :ok -> {:error, :not_leader}
      repo_check.() != :ok -> {:error, :database}
      Enum.any?(required, &(Process.whereis(&1) == nil)) -> {:error, :supervisors}
      true -> repos_check.()
    end
  end

  defp repo_check do
    case Ecto.Adapters.SQL.query(Archeto.Repo, "SELECT 1", [], timeout: 2_000) do
      {:ok, _} -> :ok
      _ -> {:error, :query}
    end
  rescue
    _ -> {:error, :exception}
  catch
    _, _ -> {:error, :exit}
  end
end
