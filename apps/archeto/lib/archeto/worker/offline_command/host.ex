defmodule Archeto.Worker.OfflineCommand.Host do
  @moduledoc """
  The host backend of `Archeto.Worker.OfflineCommand`: the bubblewrap jail
  (`Archeto.Worker.Jail`) with no network, an empty environment, a read-only
  checkout, no writable git directory and nothing of the operator's home.

  A repo with test services is `{:unavailable, :needs_test_services}`: the jail
  has no pod to run them in.

  Options: `:hide_repos` (as `Jail.wrap/2`; default every workspace repo), and
  `:network` (`:offline`, the default, or `:shared`: the same jail with the
  host's network, for the reviewer's dependency fetch, `Archeto.Worker.ReviewDeps`).
  """

  alias Archeto.Worker.{
    CredentialPaths,
    Jail,
    OfflineCommand,
    PathGuard,
    RunTmp,
    SeedPaths,
    TestServices,
    Toolchain
  }

  alias Archeto.Worker.OfflineCommand.{Checkout, Cleanup, PortRunner}

  require Logger

  # Past `timeout`'s own SIGKILL (5 s) with room to set the namespaces up.
  @grace_ms 15_000
  @home "/tmp/home"

  @spec run(map(), keyword()) :: OfflineCommand.answer()
  def run(request, opts) do
    with :ok <- no_test_services(request),
         {:ok, env} <- env(request.checkout, network(opts)) do
      Cleanup.scope(&sandboxed(request, opts, env, &1))
    end
  end

  defp no_test_services(%{workspace: workspace, repo: repo}) do
    case TestServices.terms_for(workspace, repo) do
      {:ok, []} -> :ok
      {:ok, _} -> {:unavailable, :needs_test_services}
      {:error, reason} -> {:unavailable, {:bad_test_services, reason}}
    end
  end

  defp sandboxed(%{checkout: checkout} = request, opts, env, scope) do
    token = OfflineCommand.token()
    command = OfflineCommand.command_argv(token, request.cwd, request.timeout_s, request.command)

    with {:ok, git} <- Jail.git(checkout),
         {:ok, overlays, masked_dirs} <- overlays(request, git, scope),
         {:ok, argv} <- wrap(command, request, opts, env, git, overlays, masked_dirs) do
      started = System.monotonic_time(:millisecond)

      argv
      |> PortRunner.run(
        token: token,
        scope: scope,
        deadline_ms: request.timeout_s * 1_000 + @grace_ms,
        env: client_env()
      )
      |> answer(request, System.monotonic_time(:millisecond) - started)
    else
      {:error, reason} -> {:unavailable, {:sandbox_failed, reason}}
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

  defp answer(failed, _request, _duration_ms) do
    Logger.warning("offline command: the host jail did not start: #{inspect(failed)}")
    {:unavailable, :no_sandbox}
  end

  # bwrap gets no more of the server's environment than it needs to start: its
  # own process inside the namespace keeps what it was executed with.
  defp client_env, do: [{"PATH", PortRunner.server_path()}]

  defp wrap(command, %{checkout: checkout} = request, opts, env, git, overlays, masked_dirs) do
    seed_paths = SeedPaths.resolve(request.workspace, request.repo)
    writable = Checkout.writable(checkout, seed_paths)
    blanked = blank_dirs(checkout, git)

    Jail.wrap(
      command,
      [
        worktree: checkout,
        worktree_readonly: true,
        network: if(network(opts) == :offline, do: :offline),
        hide_reads: true,
        scoped_git: true,
        clear_env: true,
        shared_tmp: false,
        blank_dirs: blanked,
        expose_paths:
          expose_paths(env, blanked) ++
            resolver_paths(network(opts)) ++ Checkout.alternates(checkout, git),
        dirs: [@home],
        scratch_paths: Enum.map(writable -- ["_build", "deps"], &Path.join(checkout, &1)),
        overlays: overlays,
        masked_dirs: masked_dirs,
        env: env
      ] ++ Keyword.take(opts, [:hide_repos])
    )
  end

  # The masks as the jail takes them. A redacted git config is written to a temp
  # directory of this run's own, removed with it.
  defp overlays(%{checkout: checkout, task_id: task_id}, git, scope) do
    masks = Checkout.masks(checkout, git)
    dirs = for {:dir, dir} <- masks, do: dir
    files = for {:file, file} <- masks, do: {"/dev/null", file}

    case for({:replace, path, content} <- masks, do: {path, content}) do
      [] ->
        {:ok, files, dirs}

      replaced ->
        with {:ok, tmp} <- RunTmp.create(task_id || "offline") do
          Cleanup.add(scope, :tmp, fn -> RunTmp.remove(tmp) end)

          copies =
            for {{path, content}, index} <- Enum.with_index(replaced) do
              copy = Path.join(tmp, "config-#{index}")
              File.write!(copy, content)
              {copy, path}
            end

          {:ok, files ++ copies, dirs}
        end
    end
  end

  defp network(opts), do: Keyword.get(opts, :network, :offline)

  # `/etc/resolv.conf` usually points into `/run`, which is blanked.
  defp resolver_paths(:offline), do: []
  defp resolver_paths(:shared), do: [PathGuard.realpath("/etc/resolv.conf")]

  defp env(checkout, network) do
    base =
      [{"PATH", PortRunner.server_path()}] ++
        case mix_home() do
          nil -> []
          dir -> [{"MIX_HOME", dir}]
        end

    case Toolchain.env(checkout, base) do
      {:ok, env} ->
        {:ok,
         env ++
           [
             {"HOME", @home},
             {"TMPDIR", "/tmp"},
             {"HEX_HOME", Path.join(@home, ".hex")},
             {"XDG_CACHE_HOME", Path.join(@home, ".cache")},
             {"LANG", System.get_env("LANG") || "C.UTF-8"}
           ] ++ offline_env(network)}

      {:error, reason} ->
        {:unavailable, reason}
    end
  end

  defp offline_env(:offline), do: [{"HEX_OFFLINE", "1"}]
  defp offline_env(:shared), do: []

  # The operator's Hex archive and rebar3, read-only.
  defp mix_home do
    dir =
      case System.get_env("MIX_HOME") do
        dir when is_binary(dir) and dir != "" -> Path.expand(dir)
        _ -> Path.expand(".mix", System.user_home!())
      end

    if File.dir?(dir), do: dir
  end

  # Everything that holds somebody's files or a host service's socket. The
  # checkout, the toolchain and the git objects are bound back over these.
  defp blank_dirs(checkout, git) do
    home = System.user_home!()

    [
      home,
      PathGuard.realpath(home),
      "/home",
      "/root",
      "/run",
      "/var/lib",
      Archeto.Env.data_home(),
      main_checkout(checkout, git)
    ]
    |> Enum.filter(&blankable?/1)
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1)
  end

  # The repo the checkout was made from may hold the operator's own untracked
  # files; only its git directory is needed, and that is bound back.
  defp main_checkout(checkout, %{main_repo: main}) when is_binary(main),
    do: if(main != checkout, do: main)

  defp main_checkout(checkout, %{common_dir: common}) do
    root = Path.dirname(common)
    if Path.basename(common) == ".git" and root != checkout, do: root
  end

  defp main_checkout(_checkout, _git), do: nil

  defp blankable?(dir) do
    is_binary(dir) and dir != "/" and
      match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir)) and
      match?({:ok, _}, File.ls(dir))
  end

  # The toolchain, when it lives under something blanked (mise, asdf, `~/.mix`,
  # rustup, a PATH entry). Never the home itself and never a credential
  # directory. What is not under a blanked directory is already there.
  defp expose_paths(env, blanked) do
    home = System.user_home!()
    path = env |> List.keyfind("PATH", 0, {"PATH", ""}) |> elem(1) |> String.split(":")
    mix = for {"MIX_HOME", dir} <- env, do: dir

    known =
      Enum.map(~w(.local/share/mise .asdf .rustup .cargo/bin .nvm/versions), &Path.join(home, &1))

    configured =
      ~w(MISE_DATA_DIR ASDF_DATA_DIR RUSTUP_HOME)
      |> Enum.map(&System.get_env/1)
      |> Enum.concat(Application.get_env(:archeto, :worker_toolchain_roots) || [])
      |> Enum.reject(&(&1 in [nil, ""]))

    installs = Enum.flat_map(path, &install_root(&1, blanked))

    (path ++ installs ++ mix ++ known ++ configured ++ ["/run/current-system"])
    |> Enum.filter(fn dir -> Enum.any?(blanked, &under?(&1, dir)) and exposable?(dir, home) end)
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1)
  end

  # A `bin` on PATH is part of an install (`erl` needs its `lib`): the install
  # comes too, when it is deep enough not to be a whole tool home (`~/.local`,
  # `~/.cargo` hold credentials and keyrings beside their `bin`).
  defp install_root(entry, blanked) do
    root = Path.dirname(entry)

    with "bin" <- Path.basename(entry),
         true <- File.dir?(Path.join(root, "lib")),
         [_ | _] = holders <- Enum.filter(blanked, &under?(&1, root)),
         holder = Enum.max_by(holders, &byte_size/1),
         [_, _ | _] <- root |> Path.relative_to(holder) |> Path.split() do
      [root]
    else
      _ -> []
    end
  end

  defp exposable?(path, home) do
    Path.type(path) == :absolute and File.exists?(path) and
      Enum.all?([Path.expand(path), PathGuard.realpath(path)], fn candidate ->
        not (candidate == "/" or contains?(candidate, home) or secret_location?(candidate, home))
      end)
  end

  defp under?(dir, path), do: String.starts_with?(path, dir <> "/")

  defp contains?(dir, path), do: path == dir or String.starts_with?(path, dir <> "/")

  defp secret_location?(path, home) do
    (CredentialPaths.dirs() ++ CredentialPaths.files() ++ ~w(.hex .npmrc .gnupg .config/mise))
    |> Enum.any?(&contains?(Path.join(home, &1), path))
  end
end
