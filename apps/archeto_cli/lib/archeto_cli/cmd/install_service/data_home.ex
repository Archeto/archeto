defmodule ArchetoCli.Cmd.InstallService.DataHome do
  @moduledoc """
  The data home `archeto install service` pins into the service definition
  (bd-56wi24), resolved once per install so the wrapper script, the env file
  (`Archeto.Footprint.env_file/1`), the plist / unit and the server's
  database, pid and accounts all agree.

  A launchd job (and a systemd unit) runs with the real `HOME`, not the
  installing shell's environment, so a data home that is only *implied* by the
  installer's `ARB_HOME` / `HOME` is lost: the server derives its own from the
  runtime `HOME` and lands somewhere else. Release installs therefore always
  export `WARDMAST_DATA_HOME` (and the legacy `ARB_DATA_HOME`), even when it
  equals the default.

  Precedence for a **release** install, first match wins:

    1. `:explicit_env` — `ARCHETO_DATA_HOME`, `WARDMAST_DATA_HOME` (legacy
       `ARB_DATA_HOME` / `ARBITER_DATA_HOME`) set in the installing shell;
    2. the `:bd2_arbiter_home` test seam (reported as `:default`);
    3. `:arb_home_release` — `ARB_HOME` set: the data home under it
       (`Archeto.Env.default_data_home/1`: `.archeto`, else an existing
       `.wardmast` / `.arbiter`), or `ARB_HOME` itself when `current/` lives
       there;
    4. `:default` — `ArchetoCli.LocalServer.default_install_home/0`, which is
       `Archeto.Env.data_home/0` (`$HOME/.archeto`, or the existing
       `~/.wardmast` of an install not yet migrated). Never a closed desktop
       app's home: `archeto server deploy` follows the same rule.

  A **dev** (source checkout) install keeps `ARB_HOME` meaning the checkout and
  never copies it into the data home: the data home is `Archeto.Env.data_home/0`
  and is only *exported* when the operator set it explicitly (`explicit/0`).
  """

  alias ArchetoCli.Cmd.InstallService.Unit
  alias ArchetoCli.LocalServer

  @type source :: :explicit_env | :arb_home_release | :default
  @type t :: %{path: String.t(), source: source()}

  @doc """
  The data home explicitly set in the installing shell (`ARCHETO_DATA_HOME`,
  `WARDMAST_DATA_HOME`, else legacy `ARB_DATA_HOME` / `ARBITER_DATA_HOME`;
  empty counts as unset, the `Archeto.Env` order), expanded; or `nil`.
  """
  @spec explicit() :: String.t() | nil
  def explicit do
    ~w(ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME)
    |> Enum.find_value(fn name ->
      case System.get_env(name) do
        value when value in [nil, ""] -> nil
        value -> Path.expand(value)
      end
    end)
  end

  @doc "Resolve the data home for an install of the checkout/release at `root`."
  @spec resolve(String.t()) :: t()
  def resolve(root) do
    if Unit.dev_checkout?(root), do: resolve_dev(), else: resolve_release(root)
  end

  @doc "Resolve for a release install (`ARB_HOME` may hold the release)."
  @spec resolve_release(String.t()) :: t()
  def resolve_release(root) do
    cond do
      path = explicit() ->
        %{path: path, source: :explicit_env}

      seam = Process.get(:bd2_arbiter_home) ->
        %{path: seam, source: :default}

      System.get_env("ARB_HOME") not in [nil, ""] ->
        %{path: arb_home_data(root), source: :arb_home_release}

      true ->
        %{path: LocalServer.default_install_home(), source: :default}
    end
  end

  @doc "Resolve for a dev (checkout) install: never derived from `ARB_HOME`."
  @spec resolve_dev() :: t()
  def resolve_dev do
    case explicit() do
      nil -> %{path: Unit.arbiter_home_path(), source: :default}
      path -> %{path: path, source: :explicit_env}
    end
  end

  @doc "The JSON / text name of a source."
  @spec source_label(source()) :: String.t()
  def source_label(:explicit_env), do: "explicit env (WARDMAST_DATA_HOME)"
  def source_label(:arb_home_release), do: "ARB_HOME release"
  def source_label(:default), do: "default"

  # The data home under `ARB_HOME` (`.archeto`, else an existing `.wardmast` /
  # `.arbiter`), or `ARB_HOME` itself when `current/` lives there.
  defp arb_home_data(root) do
    nested = Archeto.Env.default_data_home(root)

    cond do
      release_here?(nested) -> nested
      release_here?(root) -> root
      true -> nested
    end
  end

  defp release_here?(home), do: Archeto.ReleaseBin.release?(Path.join(home, "current"))
end
