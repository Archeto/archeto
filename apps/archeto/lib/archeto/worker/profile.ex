defmodule Archeto.Worker.Profile do
  @moduledoc """
  A repo's toolchain profile: what a worker has to know about the language a repo
  is written in (bd-8pqw6x, epic bd-dz4he0).

  A profile is a module implementing this behaviour. The registry holds two:

    * `elixir` (`Archeto.Worker.Profile.Elixir`) — the constants the image, deps
      cache and worktree seeding modules use;
    * `generic` (`Archeto.Worker.Profile.Generic`) — a no-op: no pin files,
      lockfile, build artifacts or deps seed.

  ## Which profile a repo gets

  `worker.repos.<repo>.profile`, when set, is either a registered name or a custom
  object that extends one:

      {"worker": {"repos": {
        "my-app":  {"profile": "elixir"},
        "my-tool": {"profile": {"extends": "generic",
                                "lockfiles": ["go.sum"],
                                "deps_seed_script": "go mod download"}}
      }}}

  A custom object replaces the keys it names (`pin_files`, `lockfiles`,
  `artifact_dirs`, `deps_seed_script`) and inherits the rest from
  `extends`. Lists replace; they are not appended to.

  Unset, the profile is detected from the root of the repo's **default branch**
  tree, never a worker's branch or working tree (the supply-chain rule
  `Archeto.Worker.Image` follows): a root `mix.exs` is `elixir`, anything else is
  `generic`.

  `resolve/2` answers both. No consumer reads a repo's resolved profile yet: the
  image, deps cache and seeding modules still use `Profile.Elixir`'s constants
  for every repo, so declaring a profile changes no behaviour.
  """

  alias Archeto.Tasks.RepoConfig
  alias Archeto.Worker.Image

  @doc "The registry name, as `worker.repos.<repo>.profile` spells it."
  @callback name() :: String.t()

  @doc "Root-level files whose presence on the default branch detects this profile."
  @callback markers() :: [String.t()]

  @doc "Files pinning the toolchain versions."
  @callback pin_files() :: [String.t()]

  @doc "Dependency lockfiles."
  @callback lockfiles() :: [String.t()]

  @doc "Repo-relative directories holding fetched dependencies and build output."
  @callback artifact_dirs() :: [String.t()]

  @doc "The toolchain versions assumed when the repo pins none."
  @callback default_toolchain() :: %{optional(atom()) => String.t()}

  @doc "The shell script that fetches and compiles dependencies, or `nil` for none."
  @callback deps_seed_script() :: String.t() | nil

  # Detection tries these in order; `generic` has no markers and is the fallback.
  @profiles [__MODULE__.Elixir, __MODULE__.Generic]
  @fallback __MODULE__.Generic

  @list_keys ["pin_files", "lockfiles", "artifact_dirs"]
  @override_keys @list_keys ++ ["deps_seed_script"]

  @enforce_keys [:name, :module, :source]
  defstruct [
    :name,
    :module,
    :source,
    :deps_seed_script,
    custom?: false,
    pin_files: [],
    lockfiles: [],
    artifact_dirs: [],
    default_toolchain: %{}
  ]

  @typedoc """
  A resolved profile. `name` and `module` are the registered profile (a custom
  object's `extends`, with `custom?: true`); `source` says whether the config or
  detection chose it.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          module: module(),
          source: :configured | :detected,
          custom?: boolean(),
          pin_files: [String.t()],
          lockfiles: [String.t()],
          artifact_dirs: [String.t()],
          default_toolchain: %{optional(atom()) => String.t()},
          deps_seed_script: String.t() | nil
        }

  @doc "The registered profile names."
  @spec names() :: [String.t()]
  def names, do: Enum.map(@profiles, & &1.name())

  @doc "The module registered as `name`."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch(name) do
    case Enum.find(@profiles, &(&1.name() == name)) do
      nil -> :error
      module -> {:ok, module}
    end
  end

  @doc """
  The profile of a repo: its `worker.repos.<repo>.profile` in `workspace` (a
  `Workspace`, any config-bearing map, or `nil`), else detected from `source`'s
  default branch (`Archeto.Worker.Image.RepoSource`). A configured profile reads
  no checkout.

  A configured value the validator would refuse is `{:error, {:invalid_profile,
  message}}`, never a silent detection.
  """
  @spec resolve(term(), Image.RepoSource.t()) :: {:ok, t()} | {:error, term()}
  def resolve(workspace, %{repo: repo, path: path, default_branch: default_branch}) do
    case configured(workspace, repo) do
      nil -> detect(path, default_branch)
      value -> from_config(value, repo)
    end
  end

  @doc "Detect the profile from the root of `default_branch`'s committed tree."
  @spec detect(String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def detect(repo_path, default_branch) do
    with {:ok, ref} <- Image.default_ref(repo_path, default_branch),
         {:ok, files} <- root_files(repo_path, ref) do
      module =
        Enum.find(@profiles, @fallback, fn profile ->
          Enum.any?(profile.markers(), &MapSet.member?(files, &1))
        end)

      {:ok, spec(module, :detected)}
    end
  end

  @doc """
  Check a `worker.repos.<repo>.profile` value. The error message is meant to
  follow the key's path (`worker.repos.<repo>.profile`).
  """
  @spec validate_config(term()) :: :ok | {:error, String.t()}
  def validate_config(name) when is_binary(name) do
    case fetch(name) do
      {:ok, _module} -> :ok
      :error -> {:error, ~s( must be one of #{quoted_names()}, or an object with "extends")}
    end
  end

  def validate_config(%{} = custom) do
    with :ok <- check_extends(custom["extends"]),
         :ok <- check_keys(custom) do
      Enum.reduce_while(@override_keys, :ok, fn key, :ok ->
        case check_override(key, Map.fetch(custom, key)) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  def validate_config(_other),
    do: {:error, ~s( must be a profile name (#{quoted_names()}\) or an object with "extends")}

  defp quoted_names, do: Enum.map_join(names(), ", ", &~s("#{&1}"))

  defp check_extends(name) do
    case fetch(name) do
      {:ok, _module} -> :ok
      :error -> {:error, ".extends must be one of #{quoted_names()}"}
    end
  end

  defp check_keys(custom) do
    case Map.keys(custom) -- ["extends" | @override_keys] do
      [] ->
        :ok

      unknown ->
        {:error,
         " has unknown key(s) #{Enum.join(unknown, ", ")} " <>
           "(expected extends, #{Enum.join(@override_keys, ", ")})"}
    end
  end

  defp check_override(_key, :error), do: :ok

  defp check_override("deps_seed_script", {:ok, script}) do
    if is_binary(script) and String.trim(script) != "",
      do: :ok,
      else: {:error, ".deps_seed_script must be a non-empty string"}
  end

  defp check_override(key, {:ok, paths}) do
    if is_list(paths) and Enum.all?(paths, &repo_relative?/1),
      do: :ok,
      else: {:error, ".#{key} must be a list of repo-relative paths (no .. or .git)"}
  end

  defp repo_relative?(path) when is_binary(path) do
    segments = Path.split(path)

    segments != [] and Path.type(path) == :relative and
      not Enum.any?(segments, &(&1 in [".", "..", ".git"]))
  end

  defp repo_relative?(_), do: false

  # Per repo only: the repo key is matched the way `repo_paths` keys are.
  defp configured(%{config: %{"worker" => %{"repos" => %{} = repos}}}, repo) do
    case RepoConfig.find_entry(repos, repo) do
      %{"profile" => value} -> value
      _ -> nil
    end
  end

  defp configured(_workspace, _repo), do: nil

  defp from_config(value, repo) do
    case validate_config(value) do
      :ok -> {:ok, build(value)}
      {:error, message} -> {:error, {:invalid_profile, "worker.repos.#{repo}.profile" <> message}}
    end
  end

  defp build(name) when is_binary(name) do
    {:ok, module} = fetch(name)
    spec(module, :configured)
  end

  defp build(%{"extends" => name} = custom) do
    overrides =
      for key <- @override_keys, Map.has_key?(custom, key), do: {override_field(key), custom[key]}

    struct!(build(name), [custom?: true] ++ overrides)
  end

  defp override_field("pin_files"), do: :pin_files
  defp override_field("lockfiles"), do: :lockfiles
  defp override_field("artifact_dirs"), do: :artifact_dirs
  defp override_field("deps_seed_script"), do: :deps_seed_script

  defp spec(module, source) do
    %__MODULE__{
      name: module.name(),
      module: module,
      source: source,
      pin_files: module.pin_files(),
      lockfiles: module.lockfiles(),
      artifact_dirs: module.artifact_dirs(),
      default_toolchain: module.default_toolchain(),
      deps_seed_script: module.deps_seed_script()
    }
  end

  defp root_files(repo_path, ref) do
    case Image.git(repo_path, ["ls-tree", "--name-only", ref]) do
      {out, 0} -> {:ok, out |> String.split("\n", trim: true) |> MapSet.new()}
      {out, status} -> {:error, {:git_failed, status, String.trim(out)}}
    end
  end
end
