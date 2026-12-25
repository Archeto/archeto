defmodule Archeto.Worker.OfflineCommand.Remote do
  @moduledoc """
  `Archeto.Worker.OfflineCommand` on a machine node or a cluster (bd-766yji): a
  command-only run, dispatched without an agent session. The spec has
  `network: "none"`, no secret, a read-only checkout of the head and the repo's
  image (`ContainerSpawn.command_run_spec/1`); the node enforces the rest from its
  `offline` block (`NodeAgent.Run`, `NodeAgent.K8s.PodSpec`). The result is the
  run's exit status and output.

  Only the checkout's **committed head** travels: a node is seeded from a bundle,
  so uncommitted changes are not there.

  The run takes a slot on the node while it lasts, or uses one the caller already
  holds there (`:slot_held_by`), and leaves one `:offline_command` `NodeEvent`
  behind (the run id, task, repo and outcome; never the command or its output). It
  is not a `worker_runs` row: no agent ran.
  """

  alias Archeto.NodeAgent.RunSpec
  alias Archeto.Nodes
  alias Archeto.Nodes.{Overview, Placement}
  alias Archeto.Worker.{ContainerSpawn, OfflineCommand, RunTmp, SeedPaths}
  alias Archeto.Worker.Executor.Node, as: NodeExecutor
  alias Archeto.Worker.OfflineCommand.{Cleanup, PortRunner}

  # Past the limit: the `timeout` inside the container and the node's own
  # container timeout both fire first, unless the node has stopped answering.
  @deadline_grace_ms 90_000

  # How much sooner than the limit a `timeout` exit may be seen, the start of the
  # run being heard of a little after it happens.
  @clock_slack_ms 2_000

  @spawn_opts [:image, :publish, :image_source, :plan, :services, :base_branch]

  @doc """
  Run `request` on the node in its `:placement`. Options: `ContainerSpawn`'s image,
  services and base options (#{Enum.map_join(@spawn_opts, ", ", &"`#{inspect(&1)}`")}),
  `:slot_held_by` (the key of a `Placement` reservation the caller holds on this node
  and leaves idle while the command runs; the run takes no second slot), and the
  test seams `:executor`, `:nodes` (placement rows) and `:deadline_grace_ms`.
  """
  @spec run(map(), keyword()) :: OfflineCommand.answer()
  def run(%{placement: {:node, chosen}} = request, opts) do
    run_id = "offline-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    name = Map.get(chosen, :name)

    Cleanup.scope(fn scope ->
      answer =
        with {:ok, node} <- current_row(chosen, opts),
             :ok <- usable(node, name),
             :ok <- take_slot(run_id, node, Keyword.get(opts, :slot_held_by)) do
          try do
            dispatch(scope, node, run_id, request, opts)
          after
            Placement.release(run_id)
          end
        end

      record(chosen, run_id, request, answer)
      answer
    end)
  end

  # The row as it is now: the caller's may be as old as the review it placed.
  defp current_row(%{id: id} = chosen, opts) do
    rows = Keyword.get_lazy(opts, :nodes, &Overview.node_rows/0)

    case Enum.find(rows, &(&1.id == id)) do
      nil -> {:unavailable, {:node_unavailable, Map.get(chosen, :name)}}
      row -> {:ok, row}
    end
  end

  @doc "Why the node in this placement row cannot take an offline run, or nil."
  @spec refusal(map()) ::
          :node_unavailable | :node_network_unenforced | :node_lacks_offline_command | nil
  def refusal(node) do
    cond do
      node.state != :online or node.health != :ready ->
        :node_unavailable

      # The operator's `allow_unenforced_network` lets agents run there. It cannot
      # make this run offline.
      "netpol_unenforced" in List.wrap(Map.get(node, :degraded)) or
          not Placement.network_enforced?(node) ->
        :node_network_unenforced

      get_in(node, [:caps, "offline_command"]) != true ->
        :node_lacks_offline_command

      true ->
        nil
    end
  end

  defp usable(node, name) do
    case refusal(node) do
      nil -> :ok
      reason -> {:unavailable, {reason, name}}
    end
  end

  # The caller's reservation stands in only while it really is on this node. The
  # `release(run_id)` after the run is then a no-op and the caller keeps its slot.
  defp take_slot(run_id, node, held_by) do
    if Enum.any?(Placement.reservations(), &(&1.task_id == held_by and &1.node == node.id)),
      do: :ok,
      else: claim(run_id, node)
  end

  defp claim(run_id, node) do
    case Placement.claim(run_id, node) do
      :ok -> :ok
      {:error, reason} -> {:unavailable, reason}
    end
  end

  defp dispatch(scope, node, run_id, request, opts) do
    case RunTmp.create(run_id) do
      {:ok, tmp_dir} ->
        Cleanup.add(scope, :tmp, fn -> RunTmp.remove(tmp_dir) end)
        token = OfflineCommand.token()

        with {:ok, %{spec: spec, checkout: checkout}} <-
               compose(node, run_id, tmp_dir, token, request, opts),
             :ok <- services_ready(node, spec) do
          execute(node, spec, checkout, token, request, opts)
        end

      {:error, reason} ->
        {:unavailable, {:tmp_dir, reason}}
    end
  end

  defp compose(node, run_id, tmp_dir, token, request, opts) do
    cwd = Path.join(request.checkout, request.cwd_rel)

    spawn_opts =
      Keyword.take(opts, @spawn_opts) ++
        [
          node: node,
          run_id: run_id,
          tmp_dir: tmp_dir,
          worktree: request.checkout,
          workspace: request.workspace,
          repo: request.repo,
          task_id: request.task_id,
          timeout_s: request.timeout_s,
          writable: writable(request),
          command: OfflineCommand.command_argv(token, cwd, request.timeout_s, request.command)
        ]

    case ContainerSpawn.command_run_spec(spawn_opts) do
      {:ok, composed} -> validated(composed)
      {:error, reason} -> {:unavailable, reason}
    end
  end

  # Only a spec the node's own allowlist accepts leaves the primary.
  defp validated(%{spec: spec} = composed) do
    case RunSpec.validate(spec) do
      {:ok, _} -> {:ok, composed}
      {:error, reason} -> {:unavailable, {:run_spec_refused, reason}}
    end
  end

  # `_build`, `deps` and the repo's seed paths that the node would accept. It makes
  # them in its shadow clone, so one missing here is not a reason to drop it.
  defp writable(request) do
    seeds =
      (SeedPaths.resolve(request.workspace, request.repo) || [])
      |> Enum.filter(&RunSpec.offline_path?/1)
      |> Enum.reject(&(hd(Path.split(&1)) in ["_build", "deps"]))

    Enum.take(Enum.uniq(["_build", "deps"] ++ seeds), 32)
  end

  defp services_ready(node, spec) do
    kinds = Enum.map(spec["services"], & &1["preset"])

    if Placement.test_services_ready?(node, %{test_services: kinds}),
      do: :ok,
      else: {:unavailable, {:node_lacks_test_services, Map.get(node, :name)}}
  end

  # `prepare/3` returns once the node reports the container started (or refuses,
  # or its own prepare budget runs out), so the limit is counted from there.
  defp execute(node, spec, checkout, token, request, opts) do
    executor = Keyword.get(opts, :executor, NodeExecutor)

    with {:ok, prepared} <- executor.prepare(node, spec, owner: self(), checkout: checkout),
         {:ok, handle} <- executor.open(prepared) do
      try do
        collect(executor, handle, token, request.timeout_s, opts)
      after
        executor.release(handle)
      end
    else
      {:error, reason} -> {:unavailable, {:node_refused, reason}}
    end
  end

  defp collect(executor, handle, token, timeout_s, opts) do
    started = System.monotonic_time(:millisecond)
    grace = Keyword.get(opts, :deadline_grace_ms, @deadline_grace_ms)
    deadline = started + timeout_s * 1_000 + grace

    case receive_run(handle, token, deadline, PortRunner.new_buffer(), %{}) do
      {:exit, _status, _buffer, %{node_lost?: true}} ->
        {:unavailable, :node_lost}

      {:exit, status, buffer, _outcome} ->
        answer(buffer, status, started, timeout_s, false)

      {:deadline, buffer} ->
        executor.stop(handle)
        answer(buffer, 124, started, timeout_s, true)
    end
  end

  defp receive_run(handle, token, deadline, buffer, outcome) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^handle, {:data, {kind, line}}} ->
        # A `:noeol` fragment is continued by the next one.
        chunk = if kind == :noeol, do: line, else: line <> "\n"
        buffer = PortRunner.append(buffer, chunk, token)
        receive_run(handle, token, deadline, buffer, outcome)

      {^handle, {:outcome, info}} ->
        receive_run(handle, token, deadline, buffer, info)

      {^handle, {:exit_status, status}} ->
        {:exit, status, buffer, outcome}
    after
      wait -> {:deadline, buffer}
    end
  end

  defp answer(buffer, status, started, timeout_s, deadline?) do
    duration = System.monotonic_time(:millisecond) - started
    run = PortRunner.finish(buffer, status, deadline?)

    timed_out? =
      deadline? or
        (status in [124, 137] and duration + @clock_slack_ms >= timeout_s * 1_000)

    if run.started?,
      do: {:ok, OfflineCommand.result(status, run.output, duration, timeout_s, timed_out?)},
      else: {:unavailable, {:run_failed, String.trim(run.output)}}
  end

  defp record(node, run_id, request, answer) do
    detail = %{"run" => run_id, "task" => request.task_id, "repo" => request.repo}

    detail =
      case answer do
        {:ok, result} ->
          Map.merge(detail, %{
            "outcome" => "exited",
            "exit_status" => result.exit_status,
            "duration_ms" => result.duration_ms,
            "timed_out" => result.timed_out?
          })

        {:unavailable, reason} ->
          # A failed run's reason carries its output, which stays off the trail.
          reason = if match?({:run_failed, _}, reason), do: :run_failed, else: reason

          Map.merge(detail, %{
            "outcome" => "unavailable",
            "reason" => inspect(reason, limit: 5, printable_limit: 200)
          })
      end

    Nodes.record(:offline_command, node.id, "offline-command", detail)
  end
end
