defmodule Archeto.Workflows.CodeReview.RemoteReview do
  @moduledoc """
  Where a **Tier-2** review runs, and how it runs on a node (bd-cb9yxg, K8S-4d;
  design bd-cyigc4 §3, §5.4).

  A Tier-2 review (`state[:review_cwd]`, set by `Archeto.Reviews.ExternalReview`)
  hands an agentic `claude` (Read/Grep/Glob/Bash) an **untrusted PR head** to
  explore. Run inside the server process that is the server's own filesystem,
  credentials and network around a reviewer an attacker's PR can steer, with no
  podman or bwrap in a cluster pod. So the workspace's `worker.placement`
  (`Archeto.Nodes.Placement.mode/1`) decides:

    * `local_only` / `prefer_local`: the review runs on the server as it always did;
    * `prefer_remote`: on a node with a free slot, else on the server;
    * `remote_only`: on a node with a free slot, and **never** on the server. With
      no slot free, `place/3` answers `{:held, info}` and the caller drops to the
      Tier-1 diff-only review (which never gives a model a checkout).

  Tier-1 (diff-only) reviews carry no `review_cwd` and stay where they are.

  ## What runs on the node

  A **read-only** `RunSpec` (`docs/design/remote-workers.md` §7.1): the PR head is
  a `PrivateClone.create_review/3` clone, seeded to the node's shadow clone and
  never collected (`"checkout" => %{"read_only" => true}`); the reviewer's argv is
  the same one the local path runs, with its write tools denied and `network:
  false` (`Checks.maybe_add_agentic_args/2`); the prompt is a read-only `prompt`
  mount fed on stdin. The primary half is `ContainerSpawn.prepare_remote/1` and
  `remote_spec/3`, exactly as a worker's; the node half is `Executor.Node`
  (`prepare/3`, `open/1`), whose Port-shaped stdout this module collects until the
  exit.

  The result is the stream-json corpus the local path reads, so the review is
  parsed, persisted and posted by `Archeto.Workflows.CodeReview.Checks` and
  `Archeto.Reviews.ExternalReview` unchanged.

  ## Test seams (`config :archeto, :code_review_remote`)

  `:placement` (`Placement.place/2`'s opts: `:nodes`, `:remote_available?`), `:prepare` (a
  1-arity fun over `ContainerSpawn.prepare_remote/1`'s opts), `:image`, `:executor` (a
  module with `Executor.Node`'s `prepare/3` and `open/1`) and `:timeout_ms`.
  """

  alias Archeto.Agents.SecurityPolicy
  alias Archeto.NodeAgent.RunSpec
  alias Archeto.Nodes.Allowlist
  alias Archeto.Nodes.Placement
  alias Archeto.Tasks.Workspace
  alias Archeto.Worker.ContainerSpawn
  alias Archeto.Worker.Executor.Node, as: NodeExecutor
  alias Archeto.Worker.GitLayout
  alias Archeto.Worker.RunTmp

  # A Tier-2 review is the long pole of a PR: the same ceiling a reviewer pass gets.
  @default_timeout_ms 30 * 60_000

  @type placement :: :local | {:node, map()} | {:held, map()}

  @doc """
  Does this workspace allow a Tier-2 review on the server? Everything but
  `remote_only` does (a missing workspace is `local_only`).
  """
  @spec local_allowed?(Workspace.t() | map() | nil) :: boolean()
  def local_allowed?(workspace), do: Placement.mode(workspace) != :remote_only

  @doc """
  Decide where a Tier-2 review of `workspace` runs. `key` names the slot a node
  placement reserves for the calling process (`release/1` gives it back).
  `opts` are `Placement.place/2`'s (`:nodes`, `:remote_available?`, ...) plus `:repo`,
  the `repo_paths` key the sandbox policy and registry are scoped to.

  A `local_only` or `prefer_local` workspace is `:local` without a node being
  looked at.
  """
  @spec place(Workspace.t() | map() | nil, String.t(), keyword()) :: placement()
  def place(workspace, key, opts \\ []) when is_binary(key) do
    mode = Placement.mode(workspace)

    if mode in [:prefer_remote, :remote_only] do
      {repo, opts} = Keyword.pop(opts, :repo)
      request = request(workspace, key, repo, mode)
      placement_opts = Keyword.merge(config(:placement, []), opts)

      case Placement.place(request, placement_opts) do
        {:ok, {:node, row}} -> {:node, row}
        {:ok, {:local, _why}} -> if(mode == :remote_only, do: held(request), else: :local)
        {:error, {:no_node_capacity, info}} -> {:held, info}
      end
    else
      :local
    end
  end

  # The placement request, built the way `PassPlacement.place/2` builds a pass's: the
  # workspace's node allowlist (`worker.placement_nodes`) and image registry bound which
  # node may take the untrusted PR head, and the sandbox policy decides whether a node can
  # run it at all. A node runs podman on a private clone; a workspace whose backend is
  # bwrap (the review checkout would be a linked worktree) is `:not_podman` and stays on
  # the server (`prefer_remote`) or is held (`remote_only`). Under `sandbox.backend: auto`
  # placement picks the backend, so the layout asked about is a private clone.
  defp request(workspace, key, repo, mode) do
    policy =
      workspace
      |> SecurityPolicy.resolve(%{}, repo)
      |> SecurityPolicy.for_subject("claude", nil)

    auto? = SecurityPolicy.auto?(policy)

    %{
      task_id: key,
      workspace_id: workspace && Map.get(workspace, :id),
      kind: :review,
      provider: :claude,
      layout: if(auto?, do: :private_clone, else: GitLayout.for_policy(policy)),
      auto?: auto?,
      local_backend: SecurityPolicy.local_backend(policy),
      no_pr?: false,
      git_credential: Placement.git_credential(workspace, repo),
      registry: Placement.image_registry(workspace, repo),
      mode: mode,
      allowed_nodes: Allowlist.selectors(workspace)
    }
  end

  defp config(key, default),
    do: :archeto |> Application.get_env(:code_review_remote, []) |> Keyword.get(key, default)

  # `Placement.place/2` never answers local for a remote_only workspace; belt and braces.
  defp held(request) do
    {:held,
     %{
       task_id: request.task_id,
       node: nil,
       mode: :remote_only,
       message: "held: worker.placement is remote_only and no node could take the review"
     }}
  end

  @doc "Give back the slot `place/3` reserved under `key`."
  @spec release(String.t()) :: :ok
  def release(key) when is_binary(key) do
    Placement.release(key)
    :ok
  end

  @doc """
  The read-only run spec for `request` (`ContainerSpawn.prepare_remote/1`'s
  result). `argv` is the reviewer's command, `prompt` is `%{path:, content:}`:
  the prompt is mounted read-only at `path` and fed to the command on stdin
  (a diff can exceed a single argument's size limit). `env` is the reviewer's
  environment: `remote_spec/3` sends all of it in the spec's `secrets` (a node
  never holds one on disk), bar the client-visible names.

  Refuses a request whose checkout is not a read-only clone, and returns only a
  spec the node's own allowlist (`RunSpec.validate/1`) accepts.
  """
  @spec build_spec(
          map(),
          [String.t()],
          %{path: String.t(), content: binary()},
          String.t(),
          [{String.t(), String.t()}]
        ) :: {:ok, map()} | {:error, term()}
  def build_spec(request, argv, %{path: path, content: content}, run_id, env \\ [])
      when is_list(argv) and is_binary(path) and is_binary(content) and is_binary(run_id) do
    with :ok <- read_only_checkout(request),
         {:ok, spec} <-
           ContainerSpawn.remote_spec(
             request,
             %{argv: ["sh", "-c", ~s(exec "$@" < #{sh_quote(path)}), "sh" | argv], env: env},
             run_id
           ) do
      spec = Map.update!(spec, "mounts", &(&1 ++ [prompt_mount(path, content)]))

      case RunSpec.validate(spec) do
        {:ok, _validated} -> {:ok, spec}
        {:error, reason} -> {:error, {:run_spec_refused, reason}}
      end
    end
  end

  defp read_only_checkout(%{checkout: %{read_only?: true}}), do: :ok
  defp read_only_checkout(_request), do: {:error, :checkout_not_read_only}

  defp prompt_mount(path, content),
    do: %{"kind" => "prompt", "path" => path, "content" => Base.encode64(content)}

  defp sh_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  @doc """
  Run the review on `node` and return what the local invoker does:
  `{:ok, text_or_raw}`-shaped results are built by the caller from the raw
  stream, so this returns `{:ok, raw}` or `{:error, reason, raw}`.

  `invocation` is `%{args: [String.t()], env: [{String.t(), String.t()}]}`: the
  reviewer's flags (`Checks`' agentic argv) and its allowlisted env. `state` must
  carry `:review_cwd`, the read-only clone of the PR head.
  """
  @spec run(map(), String.t(), %{args: [String.t()], env: [{String.t(), String.t()}]}, map()) ::
          {:ok, String.t()} | {:error, term(), String.t()}
  def run(node, prompt, %{args: _, env: _} = invocation, state) when is_binary(prompt) do
    task_id = "review-" <> to_string(Map.get(state, :review_record_id) || Ecto.UUID.generate())

    case RunTmp.create(task_id) do
      {:ok, tmp_dir} ->
        ids = %{
          task_id: task_id,
          run_id: "review-" <> Ecto.UUID.generate(),
          tmp_dir: tmp_dir,
          cwd: Map.fetch!(state, :review_cwd)
        }

        try do
          run_in(node, prompt, invocation, state, ids)
        after
          RunTmp.remove(tmp_dir)
        end

      {:error, reason} ->
        {:error, {:tmp_dir, reason}, ""}
    end
  end

  defp run_in(node, prompt, %{args: args, env: env}, state, ids) do
    %{task_id: task_id, run_id: run_id, tmp_dir: tmp_dir, cwd: cwd} = ids
    workspace = review_workspace(state)
    argv = [ContainerSpawn.claude_path() | args]

    with {:ok, policy} <- container_policy(workspace, state, cwd),
         {:ok, request} <-
           prepare(
             [
               workspace: workspace,
               repo: Map.get(state, :repo),
               provider: "claude",
               policy: policy,
               node: node,
               worktree_path: cwd,
               argv: argv,
               owner: self(),
               task_id: task_id,
               tmp_dir: tmp_dir,
               base_branch: Map.get(state, :base)
             ]
             |> maybe_image()
           ),
         {:ok, spec} <-
           build_spec(
             request,
             argv,
             %{path: Path.join(request.tmp_dir, "review-prompt.txt"), content: prompt},
             run_id,
             ContainerSpawn.apply_env(env, request)
           ),
         {:ok, prepared} <-
           executor().prepare(node, spec,
             owner: self(),
             checkout: ContainerSpawn.checkout_context(request, spec)
           ),
         {:ok, handle} <- executor().open(prepared) do
      finish(handle)
    else
      {:error, reason} -> {:error, reason, ""}
    end
  end

  # A run that exited is forgotten by its node session; one that timed out or lost its
  # node is cancelled first, so a reviewer nobody reads does not keep a slot.
  defp finish(handle) do
    result = collect(handle, timeout_ms())

    case result do
      {:error, _reason, _raw} -> executor_call(:stop, handle)
      _ -> :ok
    end

    executor_call(:release, handle)

    case result do
      {:ok, 0, raw} -> {:ok, raw}
      {:ok, code, raw} -> {:error, {:claude_failed, code, String.trim(raw)}, raw}
      {:error, reason, raw} -> {:error, reason, raw}
    end
  end

  defp container_policy(workspace, state, cwd) do
    repo = Map.get(state, :repo)

    case ContainerSpawn.pass_policy(workspace, repo, "claude", cwd) do
      nil -> {:error, {:remote_review_unavailable, :not_podman}}
      policy -> {:ok, policy}
    end
  end

  defp maybe_image(opts) do
    case config(:image, nil) do
      image when is_binary(image) -> Keyword.put(opts, :image, image)
      _ -> opts
    end
  end

  defp prepare(opts) do
    case config(:prepare, nil) do
      fun when is_function(fun, 1) -> fun.(opts)
      _ -> ContainerSpawn.prepare_remote(opts)
    end
  end

  defp executor,
    do: config(:executor, nil) || NodeExecutor

  defp timeout_ms,
    do: config(:timeout_ms, nil) || @default_timeout_ms

  defp executor_call(fun, handle) do
    mod = executor()

    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 1),
      do: apply(mod, fun, [handle]),
      else: :ok
  end

  defp review_workspace(%{workspace: %Workspace{} = ws}), do: ws
  defp review_workspace(_state), do: nil

  @doc """
  Collect a placed run's Port-shaped messages (`Archeto.Worker.Executor`) until its
  exit. `{:ok, exit_code, raw}`, or `{:error, :node_lost | :timeout, raw}`.
  """
  @spec collect(term(), non_neg_integer()) ::
          {:ok, integer(), String.t()} | {:error, :node_lost | :timeout, String.t()}
  def collect(handle, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    collect(handle, deadline, [], %{})
  end

  # A whole line (`:eol`) ends in a newline; a `:noeol` fragment (a line longer than the
  # Port's line buffer) is continued by the next chunk, so no newline goes inside it.
  defp chunk(:noeol, line), do: line
  defp chunk(_eol, line), do: [line, ?\n]

  defp collect(handle, deadline, lines, outcome) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^handle, {:data, {kind, line}}} ->
        collect(handle, deadline, [chunk(kind, line) | lines], outcome)

      {^handle, {:outcome, info}} ->
        collect(handle, deadline, lines, info)

      {^handle, {:exit_status, code}} ->
        raw = lines |> Enum.reverse() |> IO.iodata_to_binary()

        if Map.get(outcome, :node_lost?, false),
          do: {:error, :node_lost, raw},
          else: {:ok, code, raw}
    after
      wait ->
        {:error, :timeout, lines |> Enum.reverse() |> IO.iodata_to_binary()}
    end
  end
end
