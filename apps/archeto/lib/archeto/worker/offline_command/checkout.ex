defmodule Archeto.Worker.OfflineCommand.Checkout do
  @moduledoc """
  What an offline command may do with its checkout: where it may run, what it may
  write and what it may not read (bd-766yji).

  The checkout is a tree a worker agent wrote, so nothing in it is trusted: a
  writable path is never reached through a symlink, and the files Archeto or an
  agent left in it (MCP config with a token, agent settings, dotenv files) are
  hidden unless the repository tracks them.
  """

  alias Archeto.Worker.PathGuard

  @writable ~w(_build deps)

  # Untracked copies of these are hidden. The directories are the per-provider
  # config homes Archeto writes into a worktree (`Archeto.MCP.AgentConfig`).
  @secret_files ~w(.mcp.json .claude.json .claude/settings.local.json .claude/.credentials.json
                   .netrc .npmrc .git-credentials .env)
  @secret_dirs ~w(.arbiter .arbiter-jail .gemini .codex .qwen .grok .agents)

  @doc """
  The working directory `cwd` names inside `checkout` (already resolved):
  `{:ok, absolute, relative}`, or `{:unavailable, {:bad_cwd, cwd}}` when it is
  not a directory inside it once every symlink is followed.
  """
  @spec resolve_cwd(String.t(), term()) ::
          {:ok, String.t(), String.t()} | {:unavailable, {:bad_cwd, term()}}
  def resolve_cwd(checkout, cwd) when is_binary(cwd) do
    with :relative <- Path.type(cwd),
         false <- String.contains?(cwd, "\0"),
         abs = PathGuard.realpath(Path.join(checkout, cwd)),
         true <- abs == checkout or String.starts_with?(abs, checkout <> "/"),
         true <- File.dir?(abs) do
      {:ok, abs, Path.relative_to(abs, checkout)}
    else
      _ -> {:unavailable, {:bad_cwd, cwd}}
    end
  end

  def resolve_cwd(_checkout, cwd), do: {:unavailable, {:bad_cwd, cwd}}

  @doc """
  The paths of `checkout`, relative, that the command may write: `_build` and
  `deps` (made real directories, a symlink in their place removed) and each of
  the repo's `seed_paths` that exists inside the checkout.
  """
  @spec writable(String.t(), [String.t()] | nil) :: [String.t()]
  def writable(checkout, seed_paths) do
    base = Enum.filter(@writable, &(real_dir(Path.join(checkout, &1)) == :ok))

    seeds =
      (seed_paths || [])
      |> Enum.filter(&safe_seed?(checkout, &1))
      |> Enum.map(&Path.join(Path.split(&1)))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.reduce(seeds, base, fn path, acc ->
      if Enum.any?(acc, &within?(path, &1)), do: acc, else: acc ++ [path]
    end)
  end

  @doc """
  The writable directories of a **throwaway** copy of a checkout (a node's shadow
  clone), made as needed: each of `paths` (relative, already validated) that can
  be a real directory inside `root`. A symlink on the way is replaced; a path
  through a regular file is skipped. Parents come first.
  """
  @spec shadow_dirs(String.t(), [String.t()]) :: [String.t()]
  def shadow_dirs(root, paths) do
    paths
    |> Enum.sort()
    |> Enum.uniq()
    |> Enum.filter(fn rel ->
      Enum.reduce_while(Path.split(rel), root, fn segment, dir ->
        path = Path.join(dir, segment)

        case real_shadow_dir(path) do
          :ok -> {:cont, path}
          _ -> {:halt, false}
        end
      end) != false
    end)
  end

  defp real_shadow_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :error
      _ -> real_dir(path)
    end
  end

  defp within?(path, parent), do: path == parent or String.starts_with?(path, parent <> "/")

  defp safe_seed?(checkout, rel) do
    with true <- is_binary(rel) and rel != "" and not String.contains?(rel, ["\0", ":", ","]),
         :relative <- Path.type(rel),
         segments = Path.split(rel),
         false <- Enum.any?(segments, &(&1 in ["..", ".", ".git"])) do
      real_components?(checkout, segments)
    else
      _ -> false
    end
  end

  # Every component exists and none is a symlink.
  defp real_components?(root, segments) do
    Enum.reduce_while(segments, root, fn segment, dir ->
      path = Path.join(dir, segment)

      case File.lstat(path) do
        {:ok, %File.Stat{type: type}} when type in [:directory, :regular] -> {:cont, path}
        _ -> {:halt, false}
      end
    end) != false
  end

  defp real_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, _link_or_file} -> with :ok <- File.rm(path), do: File.mkdir(path)
      {:error, :enoent} -> File.mkdir(path)
      error -> error
    end
  end

  @doc """
  What must be hidden in `checkout`: `{:file, path}` (show it empty),
  `{:dir, path}` (show it empty) and `{:replace, path, content}` (show `content`
  instead — a git config with its credentials cut out). `git` is
  `Archeto.Worker.Jail.git/1`'s layout.
  """
  @spec masks(String.t(), map() | nil) :: [
          {:file, String.t()} | {:dir, String.t()} | {:replace, String.t(), String.t()}
        ]
  def masks(checkout, git) do
    tracked = tracked(checkout)

    files =
      for rel <- @secret_files ++ dotenv(checkout),
          not MapSet.member?(tracked, rel),
          path = Path.join(checkout, rel),
          regular?(path),
          do: {:file, path}

    dirs = Enum.flat_map(@secret_dirs, &mask_dir(checkout, &1, tracked))

    Enum.uniq(files) ++ dirs ++ config_masks(git)
  end

  # The whole directory when nothing in it is tracked, else its untracked files.
  defp mask_dir(checkout, rel, tracked) do
    path = Path.join(checkout, rel)

    cond do
      not match?({:ok, %File.Stat{type: :directory}}, File.lstat(path)) ->
        []

      not Enum.any?(tracked, &String.starts_with?(&1, rel <> "/")) ->
        [{:dir, path}]

      true ->
        for file <- files_under(path),
            not MapSet.member?(tracked, Path.relative_to(file, checkout)),
            do: {:file, file}
    end
  end

  defp files_under(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(dir, name)

          case File.lstat(path) do
            {:ok, %File.Stat{type: :directory}} -> files_under(path)
            {:ok, %File.Stat{type: :regular}} -> [path]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp dotenv(checkout) do
    case File.ls(checkout) do
      {:ok, names} -> Enum.filter(names, &String.starts_with?(&1, ".env."))
      _ -> []
    end
  end

  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  # A tree git cannot list tracks nothing, so everything that matches is hidden.
  defp tracked(checkout) do
    case System.cmd("git", ["ls-files", "-z"], cd: checkout, stderr_to_stdout: true) do
      {out, 0} -> out |> String.split("\0", trim: true) |> MapSet.new()
      _ -> MapSet.new()
    end
  end

  defp config_masks(nil), do: []

  defp config_masks(git) do
    [Path.join(git.common_dir, "config")]
    |> Enum.concat(
      Enum.map(
        Enum.reject([git.git_dir, git.common_dir], &is_nil/1),
        &Path.join(&1, "config.worktree")
      )
    )
    |> Enum.flat_map(fn path ->
      with true <- regular?(path),
           {:ok, text} <- File.read(path),
           redacted when redacted != text <- redact(text) do
        [{:replace, path, redacted}]
      else
        _ -> []
      end
    end)
  end

  @doc "A git config with URL userinfo, extra headers and credential helpers removed."
  @spec redact(String.t()) :: String.t()
  def redact(text) do
    text
    |> String.replace(~r{(://)[^/@\s"\]]+@}, "\\1redacted@")
    |> String.replace(~r/^(\s*(?:extraheader|helper|sshcommand)\s*=).*$/im, "\\1")
  end

  @doc """
  The object directories `git`'s layout borrows from outside the checkout (a
  private clone's alternates): the sandbox must show them, read-only, for git to
  work in it.
  """
  @spec alternates(String.t(), map() | nil) :: [String.t()]
  def alternates(_checkout, nil), do: []

  def alternates(checkout, %{common_dir: common}) do
    case File.read(Path.join(common, "objects/info/alternates")) do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.filter(&(Path.type(&1) == :absolute and File.dir?(&1)))
        |> Enum.reject(&within?(&1, checkout))

      _ ->
        []
    end
  end
end
