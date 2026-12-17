defmodule Wardmast.Health do
  @moduledoc """
  Readiness for `GET /readyz` (bd-7hfxfx). `GET /healthz` needs nothing from
  here: it is liveness and never touches the DB.

  Ready means: not draining (`Wardmast.Shutdown`), the Repo answers `SELECT 1`,
  and the core processes are up — the event bus (`Wardmast.PubSub`), the
  scheduler (`Wardmast.Board.Autopilot`), the merge queue
  (`Wardmast.Workflows.MergeQueueSupervisor`), the dispatch queue
  (`Wardmast.Workflows.DispatchQueueSupervisor`) and `Wardmast.Worker.Supervisor`.

  It is also not ready while `Wardmast.Repos.Provisioner` is still cloning or
  fetching the registered repos, or a clone failed (K8S-11, bd-2oszus); that
  reason names the repos (their `repo_paths` keys), nothing else about them.

  Returns only a coarse reason (`:draining | :database | :supervisors |
  {:repos, names}`), never an exception or process name, so the response leaks
  nothing.
  """

  alias Wardmast.Shutdown

  @required [
    Wardmast.PubSub,
    Wardmast.Board.Autopilot,
    Wardmast.Workflows.MergeQueueSupervisor,
    Wardmast.Workflows.DispatchQueueSupervisor,
    Wardmast.Worker.Supervisor
  ]

  @spec ready(keyword()) ::
          :ok | {:error, :draining | :database | :supervisors | {:repos, [String.t()]}}
  def ready(opts \\ []) do
    required = Keyword.get(opts, :required, @required)
    repo_check = Keyword.get(opts, :repo_check, &repo_check/0)
    repos_check = Keyword.get(opts, :repos_check, &Wardmast.Repos.Provisioner.readiness/0)

    cond do
      Shutdown.draining?() -> {:error, :draining}
      repo_check.() != :ok -> {:error, :database}
      Enum.any?(required, &(Process.whereis(&1) == nil)) -> {:error, :supervisors}
      true -> repos_check.()
    end
  end

  defp repo_check do
    case Ecto.Adapters.SQL.query(Wardmast.Repo, "SELECT 1", [], timeout: 2_000) do
      {:ok, _} -> :ok
      _ -> {:error, :query}
    end
  rescue
    _ -> {:error, :exception}
  catch
    _, _ -> {:error, :exit}
  end
end
