defmodule Archeto.Test.HomeBundleFixture do
  @moduledoc """
  Fixtures for the home-clone durability tests (K8S-12, `Archeto.Nodes.HomeBundles`):
  a bare **forge**, a **main repo** cloned from it the way `Archeto.Repos.Provisioner`
  clones one, the ticket's private clone (git layout B) under a worktree root, and a
  `Local` object store in its own directory, which survives when the "cache root"
  (the main repo and the worktree root) is wiped.

  Plain `git` with the user's and the system's config ignored.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Archeto.ObjectStore.Config, as: StoreConfig
  alias Archeto.Worker.Worktree

  @env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}]

  @spec git!(Path.t(), [String.t()], [{String.t(), String.t()}]) :: String.t()
  def git!(dir, args, env \\ []) do
    case System.cmd("git", args, cd: dir, env: @env ++ env, stderr_to_stdout: true) do
      {out, 0} -> String.trim_trailing(out)
      {out, code} -> flunk("git #{Enum.join(args, " ")} (#{code}) in #{dir}:\n#{out}")
    end
  end

  @doc """
  A bare forge at `<tmp>/forge.git` whose `main` holds a few files (the objects a thin
  bundle must leave out). Returns `%{forge: path, main: sha}`.
  """
  @spec forge!(Path.t()) :: %{forge: Path.t(), main: String.t()}
  def forge!(tmp) do
    seed = Path.join(tmp, "forge-seed")
    File.mkdir_p!(Path.join(seed, "lib"))
    git!(seed, ["init", "-q", "-b", "main"])
    identity!(seed)
    File.write!(Path.join(seed, "README.md"), "forge readme\n")

    for n <- 1..5 do
      File.write!(
        Path.join(seed, "lib/forge_#{n}.ex"),
        Enum.map_join(1..30, "", &"forge #{n} line #{&1}\n")
      )
    end

    git!(seed, ["add", "-A"])
    git!(seed, ["commit", "-q", "-m", "forge base"])
    main = git!(seed, ["rev-parse", "HEAD"])

    forge = Path.join(tmp, "forge.git")
    git!(tmp, ["clone", "-q", "--bare", seed, forge])
    File.rm_rf!(seed)
    %{forge: forge, main: main}
  end

  @doc "The main repo: a clone of `forge` at `path`, as `Repos.Provisioner` makes one."
  @spec main_repo!(Path.t(), Path.t()) :: Path.t()
  def main_repo!(forge, path) do
    File.mkdir_p!(Path.dirname(path))
    git!(Path.dirname(path), ["clone", "-q", forge, path])
    identity!(path)
    path
  end

  @doc "A `Local` object store rooted at `dir`."
  @spec store(Path.t()) :: StoreConfig.t()
  def store(dir), do: %StoreConfig{backend: :local, prefix: "", local_root: dir}

  @doc """
  Turn mirroring on for the rest of the test, against `config`, restoring the prior
  `:home_bundles` app env on exit. `extra` is merged into it.
  """
  @spec enable!(StoreConfig.t(), keyword()) :: :ok
  def enable!(%StoreConfig{} = config, extra \\ []) do
    put_env_restoring(
      :home_bundles,
      Keyword.merge([enabled: true, store: [config: config]], extra)
    )
  end

  @doc """
  Send the calling test `{:home_bundles_mirror, measurements, metadata}` for every
  `[:archeto, :home_bundles, :mirror]` event, from whichever process mirrored, for
  the rest of the test.
  """
  @spec attach_mirror_events!() :: :ok
  def attach_mirror_events! do
    test = self()
    id = "home-bundles-mirror-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        id,
        [:archeto, :home_bundles, :mirror],
        fn _event, measurements, metadata, _config ->
          send(test, {:home_bundles_mirror, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc "Point the worktree root at `root` for the rest of the test."
  @spec use_worktree_root!(Path.t()) :: :ok
  def use_worktree_root!(root), do: put_env_restoring(:worktree_root, root)

  @doc """
  Work in the clone as a node run's ingest leaves it: one commit on the branch that
  no remote has, then a checkpoint of uncommitted work (a modified tracked file, a
  new untracked one) at `refs/arbiter/checkpoint/<run>`, with that work left in the
  work tree as uncommitted. Returns `%{tip: sha, checkpoint: sha}`.
  """
  @spec node_work!(Path.t(), String.t()) :: %{tip: String.t(), checkpoint: String.t()}
  def node_work!(clone, run) do
    File.mkdir_p!(Path.join(clone, "lib"))
    File.write!(Path.join(clone, "lib/feature.ex"), "committed by the run\n")
    git!(clone, ["add", "lib/feature.ex"])
    git!(clone, ["commit", "-q", "-m", "run commit"], author_env())
    tip = git!(clone, ["rev-parse", "HEAD"])

    File.write!(Path.join(clone, "README.md"), "forge readme\nedited, uncommitted\n")
    File.write!(Path.join(clone, "lib/untracked.ex"), "untracked work\n")

    index = Path.join(System.tmp_dir!(), "hb-index-#{System.unique_integer([:positive])}")
    env = [{"GIT_INDEX_FILE", index}]

    try do
      git!(clone, ["read-tree", tip], env)
      git!(clone, ["add", "-A", "README.md", "lib/untracked.ex"], env)
      tree = git!(clone, ["write-tree"], env)
      checkpoint = git!(clone, ["commit-tree", "-p", tip, "-m", "snapshot", tree], author_env())
      git!(clone, ["update-ref", "refs/arbiter/checkpoint/" <> run, checkpoint])
      %{tip: tip, checkpoint: checkpoint}
    after
      File.rm(index)
    end
  end

  @doc """
  What a home-clone rebuild (`Archeto.Nodes.HomeBundles.Rehydrate`) leaves on disk
  when it is killed after attaching the clone, as the boot step's per-ticket timeout
  kills one: the private clone on `branch` as the main repo `main` has it, with no
  checkpoint or uncommitted work re-applied, and the rebuild's marker,
  `arbiter-rehydrate/<leaf>` in the main repo's git dir, still there. Whatever was
  at the clone's path is removed first. The rebuild sets `branch` in the main repo
  before it attaches, so a `branch` missing there is created at `:base` (default
  `HEAD`), which also goes to `Worktree.attach/3`. Returns `%{clone: path, marker: path}`.
  """
  @spec half_built!(Path.t(), String.t(), keyword()) :: %{clone: Path.t(), marker: Path.t()}
  def half_built!(main, branch, opts \\ []) do
    File.rm_rf!(Worktree.worktree_path(branch))

    {_, missing} =
      System.cmd("git", ["rev-parse", "--verify", "-q", "refs/heads/" <> branch],
        cd: main,
        env: @env,
        stderr_to_stdout: true
      )

    if missing != 0, do: git!(main, ["branch", branch, Keyword.get(opts, :base) || "HEAD"])

    {:ok, clone} =
      Worktree.attach(main, branch,
        layout: :private_clone,
        base: Keyword.get(opts, :base),
        seed: false
      )

    git_dir = git!(main, ["rev-parse", "--absolute-git-dir"])
    marker = Path.join([git_dir, "arbiter-rehydrate", Path.basename(clone)])
    File.mkdir_p!(Path.dirname(marker))
    File.write!(marker, "a-run-the-timeout-killed\n")
    %{clone: clone, marker: marker}
  end

  @doc "A fixed identity for commits made in a clone (its config may not be written)."
  @spec author_env() :: [{String.t(), String.t()}]
  def author_env do
    [
      {"GIT_AUTHOR_NAME", "run"},
      {"GIT_AUTHOR_EMAIL", "run@example.com"},
      {"GIT_COMMITTER_NAME", "run"},
      {"GIT_COMMITTER_EMAIL", "run@example.com"}
    ]
  end

  @doc "The object count a bundle's pack declares (its header), and its prerequisite shas."
  @spec bundle_shape(Path.t()) :: %{objects: non_neg_integer(), prerequisites: [String.t()]}
  def bundle_shape(path) do
    data = File.read!(path)
    [header, pack] = :binary.split(data, "\n\n")

    prerequisites =
      for "-" <> rest <- String.split(header, "\n"),
          do: rest |> String.split(" ", parts: 2) |> hd()

    <<"PACK", _version::32, objects::32, _rest::binary>> = pack
    %{objects: objects, prerequisites: prerequisites}
  end

  @doc "How many objects `revs` reach in `repo` (`git rev-list --objects`)."
  @spec object_count(Path.t(), [String.t()]) :: non_neg_integer()
  def object_count(repo, revs) do
    repo
    |> git!(["rev-list", "--objects"] ++ revs)
    |> String.split("\n", trim: true)
    |> length()
  end

  defp identity!(dir) do
    git!(dir, ["config", "user.email", "fixture@example.com"])
    git!(dir, ["config", "user.name", "fixture"])
    git!(dir, ["config", "commit.gpgsign", "false"])
  end

  defp put_env_restoring(key, value) do
    prior = Application.fetch_env(:archeto, key)
    Application.put_env(:archeto, key, value)

    on_exit(fn ->
      case prior do
        {:ok, v} -> Application.put_env(:archeto, key, v)
        :error -> Application.delete_env(:archeto, key)
      end
    end)
  end
end
