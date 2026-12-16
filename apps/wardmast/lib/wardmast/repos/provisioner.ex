defmodule Wardmast.Repos.Provisioner do
  @moduledoc """
  Boot-time git provisioning (K8S-11, bd-2oszus): clone or fetch every
  registered repo from its forge, and hold `/readyz` at 503 until that is done.

  Nothing else in the server clones a repo — `repo_paths` is only config — and a
  missing main repo breaks dispatch. In a pod the checkout is not there at all.

  ## What is provisioned

  Every `repo_paths` entry of every workspace, plus the install-wide
  `config :wardmast, :repo_paths`. An entry is a bare path string or a map:

      "server" => %{"path" => "/cache/repos/server", "url" => "https://github.com/acme/server.git"}

  | the `path`                        | outcome                                            |
  |-----------------------------------|----------------------------------------------------|
  | is a git checkout                 | `git fetch origin` (never a re-clone, never a reset) |
  | is missing or an empty directory  | `git clone <url>` (skipped when the entry has no `url`) |
  | is anything else                  | an error, naming the repo                          |

  So a host install with existing checkouts keeps working: they are only
  fetched, and one whose fetch fails (offline, expired credential) is logged and
  stays usable rather than holding the server unready. A clone failure is the
  one thing that does: the repo is missing, and dispatch for it cannot work.

  The clone is made into a sibling `.<leaf>.cloning-*` directory and renamed into
  place, so a crash never leaves a half clone that the next boot would take for a
  checkout.

  ## Credentials

  The repo's own scoped git credential (`Wardmast.Worker.HostCredential`, the one
  that pushes its branches) authenticates the clone and the fetch: its env
  (`GIT_CONFIG_PARAMETERS` helper, `GIT_SSH_COMMAND`) is passed to git, and it
  never inherits the operator's ssh agent. A repo with no scoped credential runs
  on the host's own git config, as before. Credentials embedded in a `url` are
  redacted from every error and log line.

  ## One cache root

  A private clone borrows its repo's objects through a path-based
  `objects/info/alternates` entry, so repos and worktrees must share a
  filesystem. `Wardmast.Config.Paths.cache_root/0` names the one directory that
  holds both (`repos_root/0`, `worktree_root/0`); a `path` outside it is logged.

  ## Readiness

  `readiness/1` is what `Wardmast.Health.ready/1` asks: `:ok` once every repo is
  provisioned, `{:error, {:repos, names}}` while it is not (names of the repos
  that failed; empty while the first pass is still running). A failed pass is
  retried every `:retry_ms` (default 30 s; `nil` disables) so a forge that was
  down at boot recovers without a restart. With no provisioner running (tests, a
  node agent) readiness is `:ok`.
  """

  use GenServer

  require Logger

  alias Wardmast.Config.Paths
  alias Wardmast.Mergers.Github.RepoResolver
  alias Wardmast.Tasks.RepoConfig
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Worker.HostCredential

  @default_retry_ms 30_000
  @call_timeout 1_000

  @typedoc "One repo to provision."
  @type spec :: %{
          name: String.t(),
          path: String.t() | nil,
          url: String.t() | nil,
          workspace: map() | nil
        }

  @type outcome ::
          :cloned
          | :fetched
          | {:fetch_failed, String.t()}
          | {:skipped, :no_path | :no_url | :no_origin}

  @type failure ::
          {:clone_failed, String.t()}
          | {:not_a_git_repo, String.t()}
          | {:git_credential, String.t()}
          | {:mkdir_failed, term()}

  # Per-process git env: never prompt, and give up on a stalled transfer
  # (under 1 KB/s for a minute) instead of hanging the boot.
  @git_env [
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_HTTP_LOW_SPEED_LIMIT", "1000"},
    {"GIT_HTTP_LOW_SPEED_TIME", "60"}
  ]

  # ---- client ---------------------------------------------------------------

  @doc """
  Options: `:name` (default this module), `:retry_ms`, `:workspaces` (a 0-arity
  fun returning the workspaces to read `repo_paths` from; default: every
  `Wardmast.Tasks.Workspace`).
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "`:ok` when every repo is provisioned (or nothing runs), else `{:error, {:repos, names}}`."
  @spec readiness(GenServer.server()) :: :ok | {:error, {:repos, [String.t()]}}
  def readiness(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> pid |> GenServer.call(:readiness, @call_timeout) |> readiness_result()
    end
  catch
    # Busy or dying: not ready, and no names to give.
    :exit, _ -> {:error, {:repos, []}}
  end

  defp readiness_result(:ok), do: :ok
  defp readiness_result({:error, names}), do: {:error, {:repos, names}}

  @doc """
  Block until the current pass ends: `:ok`, or `{:error, {:failed, names}}`.
  With `retry: true`, keep waiting through failed passes until one succeeds.
  """
  @spec await(GenServer.server(), timeout(), keyword()) ::
          :ok | {:error, {:failed, [String.t()]}}
  def await(server \\ __MODULE__, timeout \\ 60_000, opts \\ []) do
    GenServer.call(server, {:await, Keyword.get(opts, :retry, false)}, timeout)
  end

  @doc "Run another pass now (on demand), without waiting for it."
  @spec refresh(GenServer.server()) :: :ok
  def refresh(server \\ __MODULE__), do: GenServer.cast(server, :refresh)

  @doc """
  Provision one repo: clone it if its `path` is missing, fetch it if it is a
  checkout. Pure with respect to the server; `:git` (the executable) and `:env`
  can be overridden.
  """
  @spec ensure_clone(spec(), keyword()) :: {:ok, outcome()} | {:error, failure()}
  def ensure_clone(spec, opts \\ [])

  def ensure_clone(%{path: path}, _opts) when path in [nil, ""], do: {:ok, {:skipped, :no_path}}

  def ensure_clone(%{path: path} = spec, opts) do
    case classify(path) do
      :checkout -> fetch(spec, opts)
      :absent -> clone(spec, opts)
      :occupied -> {:error, {:not_a_git_repo, path}}
    end
  end

  @doc "Every repo to provision: workspaces' `repo_paths`, then the install-wide ones."
  @spec specs([map()]) :: [spec()]
  def specs(workspaces) do
    ws_specs =
      Enum.flat_map(workspaces, fn ws ->
        case ws.config do
          %{"repo_paths" => paths} when is_map(paths) -> entries(paths, ws)
          _ -> []
        end
      end)

    app_specs =
      :wardmast |> Application.get_env(:repo_paths, %{}) |> entries(nil)

    (ws_specs ++ app_specs)
    |> Enum.uniq_by(& &1.path)
    |> Enum.reject(&is_nil(&1.path))
  end

  defp entries(paths, workspace) when is_map(paths) do
    for {name, raw} <- paths do
      %{
        name: to_string(name),
        path: RepoConfig.repo_path_from_config(raw),
        url: RepoConfig.repo_url_from_config(raw),
        workspace: workspace
      }
    end
  end

  defp entries(_paths, _workspace), do: []

  # ---- server ---------------------------------------------------------------

  @impl true
  def init(opts) do
    # The pass and its workers are linked tasks: trap exits so a crash in one
    # reaches `handle_info({:DOWN, ...})` instead of taking this server (and
    # with it the `/readyz` 503) down.
    Process.flag(:trap_exit, true)

    state = %{
      status: :pending,
      pending: [],
      failed: [],
      waiters: [],
      running: nil,
      retry_ms: Keyword.get(opts, :retry_ms, @default_retry_ms),
      workspaces: Keyword.get(opts, :workspaces, &all_workspaces/0)
    }

    {:ok, state, {:continue, :run}}
  end

  @impl true
  def handle_continue(:run, state), do: {:noreply, start_pass(state)}

  @impl true
  def handle_call(:readiness, _from, %{status: :ok} = state), do: {:reply, :ok, state}

  def handle_call(:readiness, _from, state),
    do: {:reply, {:error, state.failed}, state}

  def handle_call({:await, retry?}, from, state) do
    case state.status do
      :ok -> {:reply, :ok, state}
      :failed when not retry? -> {:reply, {:error, {:failed, state.failed}}, state}
      _ -> {:noreply, %{state | waiters: [{from, retry?} | state.waiters]}}
    end
  end

  @impl true
  def handle_cast(:refresh, %{running: nil} = state), do: {:noreply, start_pass(state)}
  def handle_cast(:refresh, state), do: {:noreply, state}

  @impl true
  def handle_info(:retry, %{running: nil, status: :failed} = state),
    do: {:noreply, start_pass(state)}

  def handle_info(:retry, state), do: {:noreply, state}

  # Only the first pass marks every repo as outstanding. A refresh or a retry
  # keeps the readiness it already had (healthy stays `:ok`, a failed set stays
  # the failed set) so `/readyz` does not flap while `git fetch` runs.
  def handle_info({:pass_started, names}, %{status: :pending} = state),
    do: {:noreply, %{state | failed: names}}

  def handle_info({:pass_started, _names}, state), do: {:noreply, state}

  def handle_info({ref, {:done, failed}}, %{running: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_pass(%{state | running: nil}, failed)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: %{ref: ref}} = state) do
    Logger.error("Repos.Provisioner: provisioning pass crashed: #{inspect(reason)}")

    failed =
      case {state.status, state.failed} do
        # A crashed refresh of a healthy server: keep what was provisioned.
        {:ok, []} -> []
        # Crashed before the repos were even listed: never report that as ready.
        {_, []} -> ["(provisioning pass)"]
        {_, names} -> names
      end

    {:noreply, finish_pass(%{state | running: nil}, failed)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # A pass runs in its own task so `readiness/1` answers while git works.
  defp start_pass(state) do
    owner = self()
    workspaces = state.workspaces

    task =
      Task.async(fn ->
        # Trap exits so a worker's non-exception exit/throw reaches
        # `{:exit, reason}` in `provision_all/1` instead of killing the pass.
        Process.flag(:trap_exit, true)
        specs = specs(workspaces.())
        send(owner, {:pass_started, Enum.map(specs, & &1.name)})
        {:done, provision_all(specs)}
      end)

    %{state | running: task}
  end

  defp finish_pass(state, []) do
    Logger.info("Repos.Provisioner: every registered repo is provisioned")
    reply_waiters(%{state | status: :ok, failed: []}, :ok)
  end

  defp finish_pass(state, failed) do
    Logger.error("Repos.Provisioner: not ready, repo(s) failed: #{Enum.join(failed, ", ")}")
    if state.retry_ms, do: Process.send_after(self(), :retry, state.retry_ms)
    reply_waiters(%{state | status: :failed, failed: failed}, {:error, {:failed, failed}})
  end

  defp reply_waiters(state, reply) do
    {answered, keep} =
      Enum.split_with(state.waiters, fn {_from, retry?} -> reply == :ok or not retry? end)

    Enum.each(answered, fn {from, _} -> GenServer.reply(from, reply) end)
    %{state | waiters: keep}
  end

  defp provision_all(specs) do
    check_one_filesystem(specs)

    specs
    |> Task.async_stream(&provision_one/1, max_concurrency: 4, timeout: :infinity)
    |> Enum.zip(specs)
    |> Enum.flat_map(fn
      {{:ok, :ok}, _spec} -> []
      {{:ok, :failed}, spec} -> [spec.name]
      {{:exit, reason}, spec} -> log_crash(spec, reason)
    end)
    |> Enum.sort()
  end

  defp log_crash(spec, reason) do
    Logger.error("Repos.Provisioner: #{spec.name} crashed: #{inspect(reason)}")
    [spec.name]
  end

  defp provision_one(spec) do
    do_provision_one(spec)
  rescue
    e ->
      Logger.error("Repos.Provisioner: #{spec.name} crashed: #{Exception.message(e)}")
      :failed
  end

  defp do_provision_one(spec) do
    case ensure_clone(spec) do
      {:ok, :cloned} ->
        Logger.info("Repos.Provisioner: cloned #{spec.name} to #{spec.path}")
        :ok

      {:ok, :fetched} ->
        :ok

      {:ok, {:fetch_failed, message}} ->
        Logger.warning(
          "Repos.Provisioner: fetch of #{spec.name} failed, using the checkout as it is: #{message}"
        )

        :ok

      {:ok, {:skipped, reason}} ->
        Logger.warning("Repos.Provisioner: #{spec.name} skipped (#{reason})")
        :ok

      {:error, reason} ->
        Logger.error("Repos.Provisioner: #{spec.name} failed: #{inspect(reason)}")
        :failed
    end
  end

  # Alternates are absolute paths: a repo outside the cache root (or on another
  # device than the worktree root) breaks `PrivateClone` for it.
  defp check_one_filesystem(specs) do
    with root when is_binary(root) <- Paths.cache_root() do
      for %{name: name, path: path} <- specs, not inside?(path, root) do
        Logger.warning(
          "Repos.Provisioner: #{name} lives at #{path}, outside the cache root #{root}; " <>
            "its worktrees borrow objects by path and need one filesystem with it"
        )
      end
    end

    :ok
  end

  defp inside?(path, root), do: String.starts_with?(Path.expand(path), root <> "/")

  defp all_workspaces do
    Ash.read!(Workspace)
  rescue
    _ -> []
  end

  # ---- git ------------------------------------------------------------------

  defp classify(path) do
    cond do
      git_repo?(path) -> :checkout
      not File.exists?(path) -> :absent
      File.dir?(path) and File.ls(path) == {:ok, []} -> :absent
      true -> :occupied
    end
  end

  # The path itself must be the repo: `git -C <dir> rev-parse` alone would also
  # accept any directory nested inside some other repo (a cache root under a
  # source checkout), and a fetch there would touch the wrong repository.
  defp git_repo?(path) do
    File.exists?(Path.join(path, ".git")) or
      (File.regular?(Path.join(path, "HEAD")) and File.dir?(Path.join(path, "objects")))
  end

  defp fetch(spec, opts) do
    with {:ok, origin_url} <- origin(spec.path),
         {:ok, env, redact} <- git_env(spec, opts) do
      case git(["-C", spec.path, "fetch", "origin"], env, [url_secret(origin_url) | redact]) do
        {:ok, _} -> {:ok, :fetched}
        {:error, message} -> {:ok, {:fetch_failed, message}}
      end
    else
      :no_origin ->
        {:ok, {:skipped, :no_origin}}

      # A credential that cannot be minted (offline, expired) must not hold the
      # server unready for a checkout that already exists: same as a failed fetch.
      {:error, {:git_credential, message}} ->
        {:ok, {:fetch_failed, "git credential unavailable: #{message}"}}
    end
  end

  defp origin(path) do
    case System.cmd("git", ["-C", path, "remote", "get-url", "origin"], stderr_to_stdout: true) do
      {url, 0} -> {:ok, String.trim(url)}
      _ -> :no_origin
    end
  end

  defp clone(%{url: nil}, _opts), do: {:ok, {:skipped, :no_url}}

  defp clone(%{path: path, url: url} = spec, opts) do
    parent = Path.dirname(path)

    staging =
      Path.join(parent, ".#{Path.basename(path)}.cloning-#{System.unique_integer([:positive])}")

    with :ok <- mkdir(parent),
         {:ok, env, redact} <- git_env(spec, opts) do
      redact = [url_secret(url) | redact]

      try do
        with {:ok, _} <- git(["clone", "--", url, staging], env, redact, :clone),
             :ok <- install(staging, path) do
          {:ok, :cloned}
        end
      after
        File.rm_rf(staging)
      end
    end
  end

  # `path` may exist as an empty directory; `File.rename/2` replaces one.
  defp install(staging, path) do
    if File.dir?(path), do: File.rmdir(path)

    case File.rename(staging, path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:clone_failed, "could not move clone into place: #{reason}"}}
    end
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, reason}}
    end
  end

  # The repo's scoped credential env, on top of the no-prompt defaults. `{name,
  # nil}` pairs unset, as `Worktree.push/2`'s `:env` does.
  defp git_env(spec, opts) do
    case Keyword.fetch(opts, :env) do
      {:ok, env} ->
        {:ok, @git_env ++ env, []}

      :error ->
        remote = remote_slug(spec)

        case HostCredential.for_repo(spec.workspace, spec.name,
               remote: remote,
               worktree_path: spec.path
             ) do
          {:ok, nil} -> {:ok, @git_env, []}
          {:ok, cred} -> {:ok, @git_env ++ HostCredential.push_env(cred), cred.redact}
          {:error, reason} -> {:error, {:git_credential, HostCredential.format_error(reason)}}
        end
    end
  end

  defp remote_slug(%{url: url}) when is_binary(url) do
    case RepoResolver.parse(url, nested: true) do
      {:ok, {owner, name}} -> "#{owner}/#{name}"
      _ -> nil
    end
  end

  defp remote_slug(_), do: nil

  defp git(args, env, redact, kind \\ :fetch) do
    {output, status} = System.cmd("git", args, stderr_to_stdout: true, env: env)

    case status do
      0 -> {:ok, output}
      _ -> {:error, wrap(kind, scrub(output, redact))}
    end
  rescue
    e in ErlangError -> {:error, wrap(kind, Exception.message(e))}
  end

  # `fetch` reports its message bare (the caller tags it); `clone` tags here.
  defp wrap(:clone, message), do: {:clone_failed, message}
  defp wrap(:fetch, message), do: message

  defp url_secret(url) do
    case URI.parse(url) do
      %URI{userinfo: info} when is_binary(info) -> info
      _ -> nil
    end
  end

  defp scrub(text, redact) do
    redact
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.reduce(String.trim(text), &String.replace(&2, &1, "[redacted]"))
    |> String.slice(0, 2_000)
  end
end
