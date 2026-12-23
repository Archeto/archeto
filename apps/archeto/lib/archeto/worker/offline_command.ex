defmodule Archeto.Worker.OfflineCommand do
  @moduledoc """
  Run one command over a checkout with **no network, no credentials and a
  read-only source tree** (bd-766yji, `docs/design/story-planning-support.md`
  §4.3). Where `Archeto.Worker.TestRun` runs a repo's test command unsandboxed
  for the agent, this runs a command nobody vouches for.

      run(%{checkout: dir, command: "mix test", timeout_s: 600, placement: :host}, opts)
      #=> {:ok, %{exit_status: 0, output: "...", duration_ms: 812, timed_out?: false}}
      #=> {:unavailable, :no_sandbox}

  ## The request

    * `:checkout` — the tree the command reads. Read-only except `_build`, `deps`
      and the repo's `seed_paths` (`Archeto.Worker.OfflineCommand.Checkout`).
    * `:command` — a shell command line, run by `sh -c`.
    * `:cwd` — working directory relative to the checkout (default `"."`). One
      that resolves outside it is refused.
    * `:timeout_s` — 1..#{3_600}. The command and its children are stopped at it.
    * `:placement` — `:host` (the bubblewrap jail), `:podman` (a container of its
      own) or `{:node, node}` (a machine node or a cluster: a command-only run).
      It follows the round reviewer's placement; the caller decides it.
    * `:workspace`, `:repo`, `:task_id` — for the repo's test services, seed
      paths, image and the run record.

  ## The answer

  `{:ok, result}` means the command ran: whatever it exited with is in
  `:exit_status`, its combined stdout and stderr (the last #{256} KiB) in
  `:output`. `{:unavailable, reason}` means it did not run, or what happened to it
  cannot be told. There is no unsandboxed fallback and no setting that adds one:
  without a usable bubblewrap the host backend answers
  `{:unavailable, :no_sandbox}`.

  ## Known limits

  On a cluster a command can still open TCP to the controller's ports 9443/9444,
  which the pod's seed step needs; it has no client certificate and no DNS. The
  operator accepted this on 2026-12-23, and `bd-qoqi3l` tracks removing it.
  """

  alias Archeto.Worker.Jail
  alias Archeto.Worker.OfflineCommand.{Checkout, Host, Podman, Remote}

  @max_timeout_s 3_600

  @type request :: %{
          required(:checkout) => String.t(),
          required(:command) => String.t(),
          required(:timeout_s) => pos_integer(),
          required(:placement) => :host | :podman | {:node, map()},
          optional(:cwd) => String.t(),
          optional(:workspace) => term(),
          optional(:repo) => String.t() | nil,
          optional(:task_id) => String.t() | nil
        }

  @type result :: %{
          exit_status: non_neg_integer(),
          output: String.t(),
          duration_ms: non_neg_integer(),
          timed_out?: boolean()
        }

  @type answer :: {:ok, result()} | {:unavailable, term()}

  @doc """
  Run `request`. `opts` are the backends' test seams and overrides (see
  `Host`, `Podman` and `Remote`).
  """
  @spec run(request(), keyword()) :: answer()
  def run(request, opts \\ []) when is_map(request) and is_list(opts) do
    with {:ok, backend} <- backend(Map.get(request, :placement)),
         :ok <- sandbox(backend),
         {:ok, request} <- validate(request) do
      backend.run(request, opts)
    end
  end

  # First, so a host without a sandbox says so whatever else is wrong.
  defp sandbox(Host), do: if(Jail.available?(), do: :ok, else: {:unavailable, :no_sandbox})
  defp sandbox(_backend), do: :ok

  defp backend(:host), do: {:ok, Host}
  defp backend(:podman), do: {:ok, Podman}
  defp backend({:node, %{}}), do: {:ok, Remote}
  defp backend(_), do: bad(:placement)

  defp validate(request) do
    with :ok <- check_command(Map.get(request, :command)),
         :ok <- check_timeout(Map.get(request, :timeout_s)),
         {:ok, checkout} <- check_checkout(Map.get(request, :checkout)),
         cwd = Map.get(request, :cwd) || ".",
         {:ok, abs, rel} <- Checkout.resolve_cwd(checkout, cwd) do
      {:ok,
       request
       |> Map.merge(%{checkout: checkout, cwd: abs, cwd_rel: rel})
       |> Map.put_new(:workspace, nil)
       |> Map.put_new(:repo, nil)
       |> Map.put_new(:task_id, nil)}
    end
  end

  defp check_command(command) do
    if is_binary(command) and String.trim(command) != "" and
         not String.contains?(command, "\0"),
       do: :ok,
       else: bad(:command)
  end

  defp check_timeout(s) when is_integer(s) and s in 1..@max_timeout_s, do: :ok
  defp check_timeout(_), do: bad(:timeout_s)

  defp check_checkout(dir) when is_binary(dir) and dir != "" do
    if File.dir?(dir),
      do: {:ok, Archeto.Worker.PathGuard.realpath(dir)},
      else: bad(:checkout)
  end

  defp check_checkout(_), do: bad(:checkout)

  defp bad(field), do: {:unavailable, {:bad_request, field}}

  # The command as every backend runs it, inside its sandbox. The token is printed
  # first: seeing it is how a sandbox that never started is told apart from a
  # command that failed. `timeout` (GNU) is in the sandbox with the command, so it
  # stops the command's children too.
  @script ~S"""
  printf '%s\n' "$0"
  cd -- "$1" || exit 126
  exec timeout -k 5 "$2" sh -c "$3" 2>&1
  """

  @doc false
  @spec command_argv(String.t(), String.t(), pos_integer(), String.t()) :: [String.t()]
  def command_argv(token, cwd, timeout_s, command),
    do: ["sh", "-c", @script, token, cwd, Integer.to_string(timeout_s), command]

  @doc false
  @spec token() :: String.t()
  def token, do: "arbiter-offline-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @doc false
  # The result of a command that ran: `timeout` reports 124 (or 137 after its
  # SIGKILL), which a command may also exit with on its own well inside its limit.
  @spec result(non_neg_integer(), String.t(), non_neg_integer(), pos_integer(), boolean()) ::
          result()
  def result(status, output, duration_ms, timeout_s, deadline? \\ false) do
    %{
      exit_status: status,
      output: output,
      duration_ms: duration_ms,
      timed_out?: deadline? or (status in [124, 137] and duration_ms >= timeout_s * 1_000)
    }
  end
end
