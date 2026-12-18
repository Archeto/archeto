defmodule Archeto.Doctor.Platform do
  @moduledoc """
  What `arb server doctor` needs to know about the host the *server* runs on
  (`GET /api/server/platform`): its OS, the PATH it hands workers, and where the
  worker tools resolve on that PATH, and each provider CLI's detection
  (`Archeto.Agents.CliDetection`).

  The doctor CLI may run on a different machine (`WARDMAST_HOST`) and from an
  interactive shell whose PATH differs from the launchd-started server's, so the
  platform and tool lookups are answered here, on the server, never by the CLI.
  """

  alias Archeto.Agents.CliDetection
  alias Archeto.Boot.LoginShellPath
  alias Archeto.Doctor.Headless
  alias Archeto.Worker.SpawnEnv

  @tools ~w(gtimeout claude gh glab mise)

  @spec report(keyword()) :: map()
  def report(opts \\ []) do
    os = Keyword.get_lazy(opts, :os, &:os.type/0)
    home = Keyword.get_lazy(opts, :home, fn -> System.get_env("HOME") end)
    base = Keyword.get_lazy(opts, :path, fn -> System.get_env("PATH") end)
    {path, _appended} = SpawnEnv.darwin_baseline_path(base, os, home)
    path = path || ""
    find = Keyword.get(opts, :find, &find_executable/2)
    headless = Keyword.get_lazy(opts, :headless, &Headless.server_remote_only?/0)
    agy_sa = Keyword.get_lazy(opts, :agy_service_account, &Headless.agy_service_account?/0)

    clis =
      opts
      |> Keyword.get_lazy(:clis, fn -> CliDetection.detect_all(path: path) end)
      |> Enum.map(&na_when_headless(&1, headless))
      |> Enum.map(&na_when_agy_service_account(&1, agy_sa))

    db = Archeto.DbConfig.describe(Keyword.get_lazy(opts, :repo_config, &Archeto.Repo.config/0))

    %{
      os: os_name(os),
      path: path,
      server_log_path: Archeto.Config.Paths.server_log_path(),
      # bd-dt5f6c: the server's own idea of its data home, live database and pid
      # file, so `arb doctor` can spot a data-home split-brain with the CLI/unit.
      data_home: Archeto.Env.data_home(),
      database_path: if(db.flavour == :sqlite, do: db.path),
      # PG-2: host/db (password and URI redacted) for a Postgres build.
      database: db,
      pid_file_path: Archeto.SingleInstance.lock_path(),
      tools: Map.new(@tools, &{&1, find.(&1, path)}),
      # bd-5wfsj7: each provider CLI's install state and version against its
      # minimum, and how the server's PATH was built (login shell vs inherited).
      clis: clis,
      # bd-c51abk: every workspace is remote_only, so a CLI absent here is intentional.
      headless: headless,
      path_source: Keyword.get_lazy(opts, :path_source, &LoginShellPath.info/0),
      # bd-71t1wd: host capture runner readiness (node, playwright-core, chromium).
      capture_runner:
        Keyword.get_lazy(opts, :capture_runner, &Archeto.Doctor.CaptureRunner.report/0)
    }
  end

  defp na_when_headless(%{status: :missing} = cli, true) do
    %{
      cli
      | status: :na,
        detail: "n/a: workers run on remote nodes (worker.placement remote_only)"
    }
  end

  defp na_when_headless(cli, _headless), do: cli

  defp na_when_agy_service_account(%{status: :missing, provider: provider} = cli, true)
       when provider == "antigravity" do
    %{cli | status: :na, detail: "n/a: agy authenticates with a service-account credential"}
  end

  defp na_when_agy_service_account(cli, _agy_sa), do: cli

  defp os_name({:unix, name}), do: Atom.to_string(name)
  defp os_name({_family, name}), do: Atom.to_string(name)

  defp find_executable(name, path) do
    path
    |> String.split(":", trim: true)
    |> Enum.map(&Path.join(&1, name))
    |> Enum.find(&executable?/1)
  end

  defp executable?(file) do
    case File.stat(file) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end
end
