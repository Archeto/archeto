defmodule Archeto.Test.OfflineFakes do
  @moduledoc """
  Stand-ins for `bwrap` and `podman` used by the `OfflineCommand` tests (bd-766yji):
  shell scripts that record the argv they were given and then run the command on
  the host, so exit status, output, environment and time limits are exercised for
  real. Neither isolates anything: what the sandbox *would* enforce is asserted on
  the recorded argv here, and for real by the opt-in `bwrap` and `:podman` tests.
  """

  @doc "A fake `bwrap` in `dir`: honours `--chdir`, `--clearenv` and `--setenv`."
  @spec bwrap!(String.t()) :: String.t()
  def bwrap!(dir) do
    write!(dir, "bwrap", ~S"""
    #!/usr/bin/env bash
    printf '%s\0' "$@" > "$(dirname "$0")/bwrap.argv"
    env > "$(dirname "$0")/bwrap.env"
    clear=0; envs=(); cwd=
    while [ "$#" -gt 0 ]; do
      case $1 in
        --chdir) cwd=$2; shift 2 ;;
        --clearenv) clear=1; shift ;;
        --setenv) envs+=("$2=$3"); shift 3 ;;
        --) shift; break ;;
        *) shift ;;
      esac
    done
    cd "$cwd" || exit 1
    if [ "$clear" = 1 ]; then
      exec env -i "${envs[@]}" "$@"
    fi
    exec env "${envs[@]}" "$@"
    """)
  end

  @doc "A `bwrap` that fails before it runs anything, as one without user namespaces does."
  @spec broken_bwrap!(String.t()) :: String.t()
  def broken_bwrap!(dir) do
    write!(dir, "bwrap", ~S"""
    #!/bin/sh
    echo "bwrap: No permissions to create a new namespace" >&2
    exit 1
    """)
  end

  @doc """
  A fake `podman` in `dir`. Every call is appended to `podman.log` (arguments
  joined by spaces); `run` without `-d` also writes `run.argv` (NUL separated)
  and runs the words after `-- <image>` in the `-w` directory.
  """
  @spec podman!(String.t()) :: String.t()
  def podman!(dir) do
    write!(dir, "podman", ~S"""
    #!/usr/bin/env bash
    here=$(dirname "$0")
    printf '%s\n' "$*" >> "$here/podman.log"
    [ "$1" = run ] || exit 0
    [ "$2" = -d ] && exit 0
    printf '%s\0' "$@" > "$here/run.argv"
    cwd=; envs=()
    while [ "$#" -gt 0 ]; do
      case $1 in
        -w) cwd=$2; shift 2 ;;
        -e) envs+=("$2"); shift 2 ;;
        --) shift 2; break ;;
        *) shift ;;
      esac
    done
    cd "$cwd" || exit 125
    exec env "${envs[@]}" "$@"
    """)
  end

  @doc "A `podman` whose `run` fails to start the container."
  @spec broken_podman!(String.t()) :: String.t()
  def broken_podman!(dir) do
    write!(dir, "podman", ~S"""
    #!/usr/bin/env bash
    printf '%s\n' "$*" >> "$(dirname "$0")/podman.log"
    [ "$1" = run ] || exit 0
    echo "Error: unable to start the container" >&2
    exit 125
    """)
  end

  @doc "The NUL-separated argv a fake recorded in `file`."
  @spec argv(String.t()) :: [String.t()]
  def argv(file), do: file |> File.read!() |> String.split("\0") |> Enum.drop(-1)

  @doc "The values following each occurrence of `flag` in `argv`."
  @spec values([String.t()], String.t()) :: [String.t()]
  def values([flag, value | rest], flag), do: [value | values(rest, flag)]
  def values([_ | rest], flag), do: values(rest, flag)
  def values([], _flag), do: []

  @doc "A git repository with one commit holding `files` (`%{relative path => content}`)."
  @spec repo!(String.t(), %{String.t() => String.t()}) :: String.t()
  def repo!(dir, files \\ %{"README.md" => "hi\n"}) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", "main"])

    for {path, body} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, body)
      git!(dir, ["add", "-f", path])
    end

    git!(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"])
    dir
  end

  @doc "`git args` in `dir`, raising on failure."
  @spec git!(String.t(), [String.t()]) :: String.t()
  def git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  @doc """
  The run spec the primary's dispatcher composes for a private clone made under
  `dir` (`ContainerSpawn.command_run_spec/1`), as it arrives over the wire: what
  the node agent and the cluster controller are tested against.
  """
  @spec composed_spec!(String.t(), String.t()) :: map()
  def composed_spec!(dir, run_id) do
    checkout = repo!(Path.join(dir, "primary"))
    git!(checkout, ["checkout", "-qb", "feature/x"])
    git!(checkout, ["config", "arbiter.branch", "feature/x"])

    {:ok, %{spec: spec}} =
      Archeto.Worker.ContainerSpawn.command_run_spec(
        node: %{kind: :machine, caps: %{"image" => "registry"}, capacity: %{}},
        worktree: checkout,
        run_id: run_id,
        tmp_dir: Path.join(dir, "tmp"),
        command: Archeto.Worker.OfflineCommand.command_argv("tok", checkout, 7, "mix test"),
        timeout_s: 7,
        writable: ["_build", "deps"],
        image: "localhost/arbiter-dev/beam:abc123",
        publish: [
          stub: fn _ -> {:ok, %{ref: "reg.example/r/w@sha256:" <> String.duplicate("a", 64)}} end
        ]
      )

    spec |> Jason.encode!() |> Jason.decode!()
  end

  defp write!(dir, name, body) do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end
end
