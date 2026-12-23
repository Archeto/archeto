defmodule Archeto.Worker.OfflineCommand.Podman do
  @moduledoc """
  The podman backend of `Archeto.Worker.OfflineCommand`: a container of its own
  with `--network=none` (or a test-services pod, which has only `lo`), the repo's
  image and the checkout read-only. Nothing of an agent's run is in it: no git
  secrets, no credential variables, no CLI mounts, no session HOME and not its
  container's name.

  Options: `:image` (else the repo's: published, or built from its default
  branch), `:podman`, `:runner` (a stand-in for the service and teardown calls)
  and `:deps_cache` (as `ContainerSpawn`).
  """

  alias Archeto.Worker.{
    Container,
    ContainerSpawn,
    Jail,
    OfflineCommand,
    PrivateClone,
    RunTmp,
    SeedPaths,
    TestServices
  }

  alias Archeto.Worker.OfflineCommand.{Checkout, Cleanup, PortRunner}

  # `podman run --timeout` kills the container even if the server is gone; the
  # port deadline is the server's own backstop, after it.
  @run_timeout_grace_s 60
  @deadline_grace_ms 75_000

  @spec run(map(), keyword()) :: OfflineCommand.answer()
  def run(request, opts) do
    with :ok <- ready(),
         {:ok, services} <- services(request) do
      Cleanup.scope(&contained(request, opts, services, &1))
    end
  end

  defp ready do
    case Container.status() do
      :ok -> :ok
      {:error, reason} -> {:unavailable, {:podman_not_ready, reason}}
    end
  end

  defp services(%{workspace: workspace, repo: repo}) do
    with {:ok, terms} <- TestServices.terms_for(workspace, repo),
         {:ok, services} <- TestServices.resolve(terms) do
      {:ok, services}
    else
      {:error, reason} -> {:unavailable, {:bad_test_services, reason}}
    end
  end

  defp contained(%{checkout: checkout} = request, opts, services, scope) do
    podman_opts = Keyword.take(opts, [:podman, :runner])
    token = OfflineCommand.token()
    name = Container.name_for("offline-" <> String.replace_prefix(token, "arbiter-offline-", ""))

    spawn_opts =
      Keyword.merge(opts, workspace: request.workspace, repo: request.repo)

    with {:ok, tmp} <- temp_dir(request.task_id, scope),
         {:ok, image, _source} <-
           ContainerSpawn.resolve_image(spawn_opts, checkout, "claude", name),
         home = Path.join(tmp, "home"),
         :ok <- File.mkdir_p(home),
         :ok <- seed_deps(spawn_opts, checkout, image, home),
         Cleanup.add(scope, :container, fn -> Container.stop(name, podman_opts) end),
         {:ok, pod} <- start_services(name, services, podman_opts, scope),
         {:ok, git} <- Jail.git(checkout),
         {:ok, mounts} <- mounts(request, git, tmp),
         {:ok, argv} <-
           Container.wrap(
             OfflineCommand.command_argv(token, request.cwd, request.timeout_s, request.command),
             mounts ++
               [
                 worktree: checkout,
                 worktree_readonly: true,
                 image: image,
                 name: name,
                 home: home,
                 env: env(pod),
                 label_disable: true,
                 run_timeout_s: request.timeout_s + @run_timeout_grace_s
               ] ++
               if(pod, do: [pod: pod.pod], else: [network: :none]) ++
               Keyword.take(opts, [:podman])
           ) do
      started = System.monotonic_time(:millisecond)

      argv
      |> PortRunner.run(
        token: token,
        scope: scope,
        deadline_ms: request.timeout_s * 1_000 + @deadline_grace_ms,
        on_deadline: fn -> Container.stop(name, podman_opts) end,
        env: client_env()
      )
      |> answer(request, System.monotonic_time(:millisecond) - started)
    else
      {:error, reason} -> {:unavailable, {:container_failed, reason}}
    end
  end

  defp answer({:ok, %{started?: true} = run}, request, duration_ms) do
    {:ok,
     OfflineCommand.result(
       run.exit_status,
       run.output,
       duration_ms,
       request.timeout_s,
       run.deadline?
     )}
  end

  defp answer({:ok, run}, _request, _duration_ms),
    do: {:unavailable, {:container_failed, String.trim(run.output)}}

  defp answer({:error, reason}, _request, _duration_ms),
    do: {:unavailable, {:container_failed, reason}}

  # What the podman client itself needs; nothing is inherited into the container.
  defp client_env do
    inherited =
      for name <- ~w(HOME USER LOGNAME XDG_RUNTIME_DIR XDG_CONFIG_HOME XDG_DATA_HOME
                     DBUS_SESSION_BUS_ADDRESS TMPDIR CONTAINERS_CONF CONTAINERS_STORAGE_CONF),
          value = System.get_env(name),
          value != nil,
          do: {name, value}

    [{"PATH", PortRunner.server_path()} | inherited]
  end

  defp temp_dir(task_id, scope) do
    with {:ok, tmp} <- RunTmp.create(task_id || "offline") do
      Cleanup.add(scope, :tmp, fn -> RunTmp.remove(tmp) end)
      {:ok, tmp}
    end
  end

  # The same cache a local reviewer's checkout is seeded from: built from the
  # default branch's lockfile, never from this checkout.
  defp seed_deps(opts, checkout, image, home) do
    if PrivateClone.main_repo(checkout),
      do: ContainerSpawn.seed_checkout_deps(opts, checkout, image, home)

    :ok
  end

  defp start_services(_name, [], _opts, _scope), do: {:ok, nil}

  defp start_services(name, services, opts, scope) do
    pod = TestServices.pod_name(name)
    # Registered before the start: a caller that dies mid-start leaves no pod.
    Cleanup.add(scope, :pod, fn -> TestServices.teardown(pod, opts) end)

    case TestServices.start([name: name, services: services] ++ opts) do
      {:ok, started} -> {:ok, started}
      {:error, reason} -> {:error, {:test_services_unavailable, reason}}
    end
  end

  defp env(pod),
    do: [{"HEX_OFFLINE", "1"}] ++ if(pod, do: pod.env, else: [])

  # Writable directories over the read-only checkout, git read-only, and the
  # masked files shadowed by empty ones.
  defp mounts(%{checkout: checkout} = request, git, tmp) do
    writable =
      checkout
      |> Checkout.writable(SeedPaths.resolve(request.workspace, request.repo))
      |> Enum.map(&Path.join(checkout, &1))

    git_dirs =
      case git do
        %{common_dir: common} ->
          if String.starts_with?(common, checkout <> "/"), do: [], else: [common]

        nil ->
          []
      end

    empty_file = Path.join(tmp, "empty")
    empty_dir = Path.join(tmp, "empty.d")

    with :ok <- File.write(empty_file, ""),
         :ok <- File.mkdir_p(empty_dir) do
      overlays =
        checkout
        |> Checkout.masks(git)
        |> Enum.with_index()
        |> Enum.map(fn
          {{:file, path}, _} ->
            {empty_file, path}

          {{:dir, path}, _} ->
            {empty_dir, path}

          {{:replace, path, content}, index} ->
            copy = Path.join(tmp, "config-#{index}")
            File.write!(copy, content)
            {copy, path}
        end)

      {:ok,
       [
         writable_paths: writable,
         readonly_paths: git_dirs ++ Checkout.alternates(checkout, git),
         overlays: overlays
       ]}
    end
  end
end
